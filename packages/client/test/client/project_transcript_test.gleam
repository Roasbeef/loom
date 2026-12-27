//// A ticket's conversation as the router reads it: who each line is from, what
//// is left out, and where a page is cut.

import client/project_transcript.{Line, Page}
import core/accounting
import core/clock
import core/entry.{type Entry}
import core/ids
import core/json
import core/message
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Records with sequences from 1, newest first, as a branch scan answers them.
fn records(messages: List(message.AgentMessage)) -> List(Entry) {
  let #(_, made) =
    list.index_fold(
      messages,
      #(ids.generator(clock.fixed(at: 1), seed: 5), []),
      fn(state, sent, at) {
        let #(id, generator) = ids.mint_entry(state.0)
        #(generator, [
          entry.MessageEntry(id, None, at + 1, 100 + at, sent, False),
          ..state.1
        ])
      },
    )
  made
}

fn user(text: String, origin) -> message.AgentMessage {
  message.UserMessage([message.UserText(text, None)], 0, origin)
}

fn worker(content: List(message.AssistantBlock)) -> message.AgentMessage {
  message.AssistantMessage(
    content:,
    api: "a",
    provider: "p",
    model: "m",
    response_model: None,
    response_id: None,
    diagnostics: None,
    usage: accounting.zero_usage(),
    stop_reason: message.Stop,
    deferred: None,
    error_message: None,
    raw_stop_reason: None,
    end_turn: None,
    timestamp: 0,
  )
}

// A person, a delivered message, an agent and the worker each read as who they
// are. Reasoning and a tool's output are left out, and the call says how it
// ended.
pub fn each_line_says_who_it_is_from_test() {
  let call =
    message.ToolCall(
      id: "c1",
      name: "bash",
      arguments: json.Object([#("command", json.String("make test"))]),
      thought_signature: None,
      namespace: None,
    )
  let page =
    project_transcript.of_records(
      records([
        user("fix it", Some(message.TriggerOrigin("github", "gh-1", "eve"))),
        user("hurry", Some(message.Origin("p1", "Ann"))),
        user("psst", Some(message.PeerOrigin("s2", "main"))),
        worker([
          message.AssistantThinking("secret thoughts", None, False),
          message.AssistantText("Running it.", None),
          message.AssistantToolCall(call),
        ]),
        message.ToolResultMessage(
          tool_call_id: "c1",
          tool_name: "bash",
          content: [message.ToolResultText("a wall of output", None)],
          details: None,
          usage: None,
          added_tool_names: None,
          is_error: True,
          timestamp: 0,
        ),
      ]),
    )
  let assert Page(
    [
      Line(1, 100, project_transcript.Message("gh-1"), "fix it"),
      Line(2, _, project_transcript.Person, "hurry"),
      Line(3, _, project_transcript.Agent, "psst"),
      Line(4, _, project_transcript.Worker, "Running it."),
      Line(4, _, project_transcript.Step(project_transcript.Failed), step),
    ],
    None,
  ) = page
    as "every line is attributed"
  assert string.contains(step, "make test")

  let shown = json.to_string(json.Object(project_transcript.to_json(page)))
  assert !string.contains(shown, "secret thoughts")
  assert !string.contains(shown, "a wall of output")
}

// A page keeps the newest whole records that fit and names where the page
// before starts, so reading on from it misses nothing and repeats nothing.
pub fn a_page_is_cut_between_records_and_reads_on_test() {
  let long = string.repeat("x", project_transcript.said_chars)
  let all =
    records(
      list.repeat(Nil, 10)
      |> list.index_map(fn(_, at) {
        user(int.to_string(at) <> long, Some(message.Origin("p1", "Ann")))
      }),
    )
  let Page(newest, earlier) = project_transcript.of_records(all)
  let assert Some(place) = earlier as "there is more"
  let Page(before, _) =
    project_transcript.of_records(
      list.filter(all, fn(record) { record.seq < place }),
    )

  let seqs = list.map(list.append(before, newest), fn(line) { line.seq })
  assert list.take(list.reverse(seqs), list.length(newest))
    == list.map(list.reverse(newest), fn(line) { line.seq })
  assert seqs == list.unique(seqs)
  assert list.length(seqs) == 10
  assert list.all(newest, fn(line) {
    string.contains(line.words, "more characters]")
  })
}

// A window that came back full may have more before it, and one that did not is
// the start of the conversation.
pub fn a_full_window_reads_on_from_its_oldest_record_test() {
  let some = fn(count) {
    records(list.repeat(user("hi", Some(message.Origin("p1", "Ann"))), count))
  }
  assert project_transcript.of_records(some(project_transcript.window)).earlier
    == Some(1)
  assert project_transcript.of_records(some(3)).earlier == None
  assert project_transcript.of_records([]) == Page([], None)
}
