//// `/permissions` in the terminal: the listing the transcript shows for a
//// board, and what typing a forget into the composer issues
//// (protocol-change/073).
////
//// The terminal has no surface of its own for this command: the shared step
//// dispatches it, as it does `/approvals`, and writes the answer to the
//// transcript. So these drive the composer and the event fold the shipped loop
//// uses. The frame a forget puts on the wire, with the grant and the sequence
//// it echoes, is proved over a real attached lane in `session_view`
//// (`permissions_command_test`); a terminal here is on a socketless lane, which
//// notes each request it issues and writes to no socket.

import core/json
import etui/widgets/textarea as text_area
import gleam/erlang/process
import gleam/list
import gleam/option.{Some}
import session_view/attempt
import session_view/event_fold
import session_view/model.{Shared} as session_model
import session_view/protocol
import session_view/remembered
import session_view/session_channel
import session_view/shared_set
import session_view/snapshot
import session_view/step_effect
import session_view/transcript_line
import tui/effect
import tui/model as tui_model
import tui/recording
import tui/submit
import tui/view_set
import tui_test/pushed

// A model on a traced socketless lane that has completed its capture, so its
// lane may take a mutation. The trace notes each request the lane issues,
// which is how a lane without a socket says what went out.
fn traced() -> tui_model.Model {
  let base = pushed.attached()
  let trace =
    attempt.Trace(recording.observed(process.new_subject()), attempt.Id(1))
  let channel =
    session_channel.replay_traced(
      snapshot.Expected("A", "epoch", "incarnation"),
      trace,
    )
  let #(ready, _) =
    list.fold(
      pushed.transfer(1, "1:1", "recent", 10),
      #(channel, []),
      fn(acc, frame) {
        let #(channel, updates) = session_channel.receive(acc.0, frame, now: 0)
        #(channel, list.append(acc.1, updates))
      },
    )
  let quiet = session_channel.take_outputs(ready).0
  tui_model.Model(..base, shared: Shared(..base.shared, channel: Some(quiet)))
}

// The same model with the composer holding `text` and no strand running.
fn typing(model: tui_model.Model, text: String) -> tui_model.Model {
  tui_model.Model(
    ..model,
    view: model.view
      |> view_set.input(text_area.state_from_string(text))
      |> view_set.submission_mode(tui_model.SteerNow),
  )
}

// The same model with the board the daemon last listed, as `/permissions`
// leaves it after its reply.
fn listed(model: tui_model.Model) -> tui_model.Model {
  let assert Ok(board) =
    remembered.decode(
      json.Object([
        #("seq", json.Int(7)),
        #(
          "grants",
          json.Array([
            json.Object([
              #(
                "grant",
                json.Object([
                  #("type", json.String("readable_root")),
                  #("path", json.String("/repo")),
                ]),
              ),
            ]),
            json.Object([
              #(
                "grant",
                json.Object([
                  #("type", json.String("writable_root")),
                  #("path", json.String("/out")),
                ]),
              ),
            ]),
          ]),
        ),
        #("actions", json.Array([])),
      ]),
    )
  // The board is the reply to the operator\'s own listing, so it is the one a
  // typed row number names.
  tui_model.Model(
    ..model,
    shared: model.shared
      |> shared_set.remembered_ask(session_model.Listing)
      |> event_fold.apply_event(protocol.PermissionsSnapshot(board)),
  )
}

// The commands the traced lane issued, as the notes the terminal's step
// moved into its own outbox. A socketless lane notes a request instead of
// writing it, which is how a replay says what went out.
fn issued(model: tui_model.Model) -> List(String) {
  list.filter_map(model.view.outbox, fn(effect) {
    case effect {
      effect.Step(step_effect.Lane(session_channel.Note(_, event))) ->
        case event {
          attempt.Issued(_, attempt.Request(_, kind:, ..)) -> Ok(kind)
          attempt.Started(..)
          | attempt.Received(..)
          | attempt.Adopted(..)
          | attempt.Closed(..)
          | attempt.Failed(..) -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

// The lines a transcript gained, oldest first.
fn gained(before: tui_model.Model, after: tui_model.Model) -> List(String) {
  after.shared.transcript
  |> list.drop(list.length(before.shared.transcript))
  |> list.filter_map(fn(line) {
    case line {
      transcript_line.Line(speaker: transcript_line.System, text:)
      | transcript_line.Line(speaker: transcript_line.Failure, text:) ->
        Ok(text)
      transcript_line.Line(..) -> Error(Nil)
    }
  })
}

// A board with two permissions is two numbered rows, under a line that says
// how many it lists. The rows are `session_view/remembered`'s own, so the
// terminal says what the web view's list says about the same grant.
pub fn a_board_with_two_permissions_renders_two_numbered_rows_test() {
  let base = traced()
  let shown =
    listed(
      tui_model.Model(
        ..base,
        shared: shared_set.remembered_ask(base.shared, session_model.Listing),
      ),
    )
  assert gained(base, shown)
    == [
      "2 remembered permissions",
      "1. Read /repo · Approved before approvals were recorded",
      "2. Write /out · Approved before approvals were recorded",
    ]
  assert issued(shown) == [] as "the reply is written; nothing is sent for it"
}

// `/permissions forget 1` resolves the row against the board the terminal
// last listed and issues the forget, and the draft is consumed as a command.
pub fn forget_one_issues_the_forget_through_the_composer_test() {
  let base = traced()
  let sent = submit.submit(typing(listed(base), "/permissions forget 1"))
  assert issued(sent) == ["permission_forget"]
  assert text_area.value(sent.view.input) == ""
  assert sent.view.history == ["/permissions forget 1"]
}

// `/permissions forget-all` issues the same command for everything.
pub fn forget_all_issues_the_forget_test() {
  let base = traced()
  assert issued(submit.submit(typing(listed(base), "/permissions forget-all")))
    == ["permission_forget"]
}

// `/permissions` itself issues the read.
pub fn the_listing_issues_the_read_test() {
  let base = traced()
  assert issued(submit.submit(typing(base, "/permissions"))) == ["permissions"]
}

// With no listing read there is no row to name: nothing is issued, and the
// transcript says where the number comes from.
pub fn forget_one_before_a_listing_issues_nothing_test() {
  let base = traced()
  let sent = submit.submit(typing(base, "/permissions forget 1"))
  assert issued(sent) == []
  assert gained(base, sent)
    == [
      "/permissions forget names a row of a /permissions listing; run /permissions first",
    ]
}
