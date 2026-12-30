//// Two real terminals traverse daemon control, credited transfer and rendering.
//// No test injects a transcript event or submits directly to the runtime.

import client/session_socket_test
import core/entry
import core/json
import core/message
import etui/backend
import etui/widgets/textarea
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string
import host/bootstrap as host_bootstrap
import session_view/attempt
import session_view/connection_event
import session_view/model as session_model
import session_view/session_channel
import support/tui_driver
import tui
import tui/buffered
import tui/connection
import tui/daemon
import tui/daemon/selection
import tui/inbound
import tui/model as tui_model
import tui/recording
import tui/runtime
import tui/terminal_lane
import weft/poll

pub fn tui_v2_queued_final_reply_sends_one_waiting_command_without_second_enter_test() {
  session_socket_test.fixture(fn(port, token, session, _, _) {
    let address = "ws://127.0.0.1:" <> int.to_string(port) <> "/v2/control"
    let assert Ok(control) =
      daemon.connect(address, token, process.self(), 2000)
      as "terminal owns the authenticated control connection"
    let assert Ok(host) = selection.host(control, address, token)
      as "one daemon supplies session routing"
    let assert Ok(target) = selection.open(host, session)
      as "resident metadata supplies the exact incarnation"
    let inbox = connection.new_inbox()
    let assert Ok(socket) = connection.connect(target.address, token, inbox)
      as "the real conversation socket belongs to this terminal inbox"
    let issued = process.new_subject()
    let trace = attempt.Trace(recording.observed(issued), attempt.Id(1))
    let channel =
      session_channel.start_recorded(
        socket,
        target.expected,
        Some(trace),
        now: host_bootstrap.monotonic_time_ms(),
      )
    // Driven outside the terminal loop, so the subscribe the channel queued
    // is performed here rather than by the next step.
    let model =
      {
        let base = tui.new_model(inbox, target.workspace)
        tui_model.Model(
          ..base,
          shared: session_model.Shared(
            ..base.shared,
            peer: session_model.Attached,
            session: session,
          ),
        )
      }
      |> tui_model.hold_channel(channel)
      |> runtime.flush
    let #(initial, ending) = hold_snapshot_end(model, 32)
    let initial =
      inbound.accept_connection_message(runtime.stamp(initial), ending)
      |> runtime.flush
    let assert Some(channel) = initial.shared.channel
      as "initial cut keeps its channel"
    assert session_channel.mutation_available(channel)

    // Start one real periodic catch-up, then withhold only its actual final
    // response. No synthetic snapshot or direct runtime submission is used.
    // The lane is ticked at the reading it names itself rather than slept
    // up to. The daemon pushes the roster on subscribe (protocol-change/054),
    // so this lane refreshes at the pushed interval of five seconds, and the
    // lane reads no clock, so the reading it names is the one it acts at.
    let assert Some(due) = session_channel.next_due(channel)
      as "an idle lane with a cut names its next refresh"
    let #(channel, _) = session_channel.tick(channel, now: due)
    assert session_channel.in_flight(channel)
      as "one catch-up becomes due at the lane's own reading"
    let #(channel, outputs) = session_channel.take_outputs(channel)
    list.each(outputs, terminal_lane.perform)
    let #(waiting, ending) =
      hold_snapshot_end(
        tui_model.Model(
          ..initial,
          shared: session_model.Shared(..initial.shared, channel: Some(channel)),
        ),
        32,
      )
    let waiting = tui.update(backend.Paste("queued reply prompt"), waiting)
    let refused = tui.update(backend.KeyPress("enter"), waiting)
    assert textarea.value(refused.view.input) == "queued reply prompt"
      as "a genuinely incomplete cut retains the draft"
    assert refused.shared.next_id == waiting.shared.next_id
    assert refused.shared.pending_submission
      == Some(session_model.ComposerSubmission)
    assert prompts(issued) == []
    let refused = tui.update(backend.KeyPress("enter"), refused)
    let refused =
      tui.update(backend.Paste("must not replace queued intent"), refused)
    assert textarea.value(refused.view.input) == "queued reply prompt"

    // The actual final response completes the waiting intent during idle
    // progress. There is no second Enter and no mutation before this reply.
    process.send(inbox, ending)
    let admitted = tui.update(backend.Tick, refused)
    assert textarea.value(admitted.view.input) == ""
    assert admitted.shared.next_id == refused.shared.next_id + 1
    let assert [_] = prompts(issued)
      as "exactly one prompt was issued after the completed cut"
    let assert #(_, Ok(connection_event.Incoming(reply))) =
      buffered.receive(admitted.shared.inbox, 2000)
      as "the real server acknowledges the transmitted mutation"
    let assert Ok(json.Object(fields)) = json.parse(reply) as "response is JSON"
    assert list.key_find(fields, "event") == Ok(json.String("mutation_outcome"))
    connection.close(socket)
    daemon.close(control)
  })
}

// The prompt requests the lane has recorded since the last call. Its other
// notes, the subscribe, credits and frames, are read and set aside. The
// recorder is written when the runtime performs a step's effects, so by the
// time `update` returns every note of that step is already here.
fn prompts(issued) {
  collect_prompts(issued, [])
}

fn collect_prompts(issued, collected) {
  case process.receive(issued, 0) {
    Error(Nil) -> list.reverse(collected)
    Ok(recording.Attempt(attempt.Issued(_, attempt.Request(id, "prompt", _)))) ->
      collect_prompts(issued, [id, ..collected])
    Ok(_) -> collect_prompts(issued, collected)
  }
}

fn hold_snapshot_end(model: tui_model.Model, remaining: Int) {
  assert remaining > 0 as "fixture transfers have a finite frame budget"
  let assert #(inbox, Ok(incoming)) = buffered.receive(model.shared.inbox, 1000)
    as "each credited response arrives within its deadline"
  let model =
    tui_model.Model(
      ..model,
      shared: session_model.Shared(..model.shared, inbox:),
    )
  let ended = case incoming {
    connection_event.Incoming(text) -> {
      let assert Ok(json.Object(fields)) = json.parse(text)
        as "server sends JSON"
      list.key_find(fields, "event") == Ok(json.String("snapshot_end"))
    }
    connection_event.Connected -> False
    connection_event.Closed(_) | connection_event.NetworkFault(_) ->
      panic as "fixture transport failed"
  }
  case ended {
    True -> #(model, incoming)
    False ->
      hold_snapshot_end(
        inbound.accept_connection_message(runtime.stamp(model), incoming)
          |> runtime.flush,
        remaining - 1,
      )
  }
}

/// Samples the real terminal until a visible condition or an eight-second deadline.
///
/// ## Examples
///
/// ```gleam
/// // tui_v2_test.await(driver, fn(sample) { sample.model.session == selected })
/// ```
@internal
pub fn await(driver, predicate) {
  // A bound on a hang, not on speed. Eight seconds was inside what a loaded
  // hosted runner takes to carry one turn back to a terminal.
  await_within(driver, predicate, 20_000)
}

/// Samples the real terminal until a visible condition or the supplied deadline.
///
/// ## Examples
///
/// ```gleam
/// // tui_v2_test.await_within(driver, settled, 30_000)
/// ```
@internal
pub fn await_within(driver, predicate, within) {
  let outcome =
    poll.fold_until(
      clock: poll.monotonic(),
      within: within,
      every: poll.Fixed(10),
      from: "no terminal sample",
      attempt: fn(_) {
        let sample = tui_driver.play(driver, [])
        case predicate(sample) {
          True -> poll.Settled(sample)
          False ->
            poll.Pending(sample.model.shared.notice <> "\n" <> sample.frame)
        }
      },
    )
  case outcome {
    poll.Answer(sample) -> sample
    poll.RanOut(last) -> {
      let reason = "terminal deadline: " <> last
      panic as reason
    }
    poll.Failure(reason) -> panic as reason
  }
}

/// Checks rendered answers across the fixture's bounded conversation history.
///
/// Completion cards can move earlier answers above an 80-by-24 viewport. Read
/// real PageUp frames, then return to the newest frame before the next action.
/// The caller first proves exact durable contents and operation completion.
///
/// ## Examples
///
/// ```gleam
/// // tui_v2_test.assert_history_answers(driver, ["first", "second"])
/// ```
@internal
pub fn assert_history_answers(driver, answers: List(String)) -> Nil {
  let latest = tui_driver.play(driver, [])
  let frames =
    int.range(1, 8, [latest.frame], fn(frames, _) {
      let older = tui_driver.play(driver, [backend.KeyPress("pageup")])
      [older.frame, ..frames]
    })
  assert list.all(answers, fn(answer) {
    list.any(frames, fn(frame) { string.contains(frame, answer) })
  })
    as "every expected answer is rendered in the bounded history traversal"

  // The fixture's next prompt and streaming assertions start at the newest
  // viewport, just as they did before inspecting the older answer rows.
  let restored =
    int.range(1, 8, latest, fn(_, _) {
      tui_driver.play(driver, [backend.KeyPress("pagedown")])
    })
  assert restored.model.view.scroll_offset == 0
    as "history inspection returns the terminal to the newest viewport"
}

fn synchronized(sample: tui_driver.Sample) {
  case sample.model.shared.peer, sample.model.shared.captured {
    session_model.Attached, Some(_) -> True
    _, _ -> False
  }
}

fn users(sample: tui_driver.Sample) {
  list.filter_map(sample.model.shared.records, fn(record) {
    case record.entry {
      entry.MessageEntry(message: message.UserMessage(content:, ..), ..) ->
        Ok(
          list.filter_map(content, fn(block) {
            case block {
              message.UserText(text, _) -> Ok(text)
              message.UserImage(..) -> Error(Nil)
            }
          })
          |> string.join("\n"),
        )
      _ -> Error(Nil)
    }
  })
}

fn assistant_settled(sample: tui_driver.Sample) {
  list.any(sample.model.shared.records, fn(record) {
    case record.entry {
      entry.MessageEntry(message: message.AssistantMessage(content:, ..), ..) ->
        list.any(content, fn(block) {
          case block {
            message.AssistantText(text, _) -> text != ""
            _ -> False
          }
        })
      _ -> False
    }
  })
  && list.all(sample.model.shared.strands, fn(strand) {
    strand.live_phase == option.None
  })
}

pub fn tui_v2_two_terminals_validate_initial_cuts_and_share_a_real_turn_test() {
  session_socket_test.fixture(fn(port, token, session, epoch, _) {
    let address = "ws://127.0.0.1:" <> int.to_string(port) <> "/v2/control"
    let assert Ok(alice) = tui_driver.start(address, token, session)
      as "first terminal authenticates daemon control and starts explicit selection"
    let assert Ok(bob) = tui_driver.start(address, token, session)
      as "second terminal has independent control and conversation lifetimes"
    let a = await(alice.data, synchronized)
    let b = await(bob.data, synchronized)
    let assert Some(#(a_cut, _)) = a.model.shared.captured
      as "Alice adopted a validated cut"
    let assert Some(#(b_cut, _)) = b.model.shared.captured
      as "Bob adopted a validated cut"
    assert a_cut.attachment.expected.epoch == epoch
    assert a_cut.attachment.expected == b_cut.attachment.expected
    assert a_cut.attachment.connection_id != b_cut.attachment.connection_id

    let _ =
      tui_driver.play(alice.data, [
        backend.Paste("shared-v2-turn"),
        backend.KeyPress("enter"),
      ])
    let a =
      await(alice.data, fn(sample) {
        list.contains(users(sample), "shared-v2-turn")
      })

    // A sample pairs the newest model with the last frame painted, so the
    // record can arrive one frame before the attribution it is drawn with.
    // Waiting for both keeps the claim that Bob's screen names the author.
    let b =
      await(bob.data, fn(sample) {
        list.contains(users(sample), "shared-v2-turn")
        && string.contains(sample.frame, "Owner:")
      })
    assert list.filter(users(a), fn(text) { text == "shared-v2-turn" })
      == ["shared-v2-turn"]
    assert list.filter(users(b), fn(text) { text == "shared-v2-turn" })
      == ["shared-v2-turn"]
    let a = await(alice.data, assistant_settled)
    let b = await(bob.data, assistant_settled)
    assert a.model.shared.records == b.model.shared.records
      as "both terminals reconcile the committed assistant result after operation settlement"
    tui_driver.stop(bob.data)
    tui_driver.stop(alice.data)
    Nil
  })
}
