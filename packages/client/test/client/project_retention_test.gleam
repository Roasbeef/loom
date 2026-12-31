//// The snapshot document's version, which is what keeps a build that does not
//// know the catalogue agent, or the owner's own batches, from loading a state
//// that depends on them.

import client/project_conversation
import client/project_records
import client/project_relay_outbox
import client/project_retention.{
  Original, WithAgents, WithNews, WithOwnerPostsApart,
}
import gleam/dict
import gleam/option.{None, Some}
import gleam/string
import project/engine
import project/event
import project/gate
import project/model
import project/state

fn config() -> state.Config {
  state.Config(
    project: model.ProjectId("p1"),
    workspace: "/w",
    max_workers: 1,
    queue_limit: 1,
    attention_limit: 1,
    policy_version: "v1",
  )
}

/// A state holding one offered trigger, with or without a chosen agent.
fn holding(agent: option.Option(String)) -> state.State {
  let id = model.TriggerId("c1")
  let trigger =
    model.Trigger(
      id:,
      source: model.SourceId("github"),
      thread: model.ThreadId("t1"),
      actor: model.ActorId("a1"),
      inputs: model.Inputs(
        model.Owner,
        model.Addressed,
        None,
        model.AnswersWithheld,
      ),
      generation: 0,
      at_ms: 1,
    )
  let record =
    state.TriggerRecord(
      trigger:,
      admission: gate.Admitted(
        model.Explicit,
        model.FromComposer,
        model.ApprovalsNotGranted,
      ),
      fate: state.Offered,
      judgement: None,
      agent:,
    )
  state.State(
    ..state.start(config()),
    triggers: dict.from_list([#(id, record)]),
  )
}

fn document(layout: project_retention.Layout) -> project_retention.Document {
  project_retention.Document(
    layout,
    "{}",
    [],
    [],
    [],
    [],
    project_relay_outbox.empty,
    routines: [],
  )
}

pub fn a_state_with_no_agent_keeps_the_original_layout_test() {
  assert project_retention.layout_of(holding(None)) == Original
  assert string.starts_with(
    project_retention.encode(document(Original)),
    "{\"v\":1,",
  )
}

pub fn a_state_that_carries_an_agent_is_written_as_version_two_test() {
  assert project_retention.layout_of(holding(Some("small fixes"))) == WithAgents
  let text = project_retention.encode(document(WithAgents))
  assert string.starts_with(text, "{\"v\":2,")
  assert project_retention.decode(text) == Ok(document(WithAgents))
}

pub fn a_state_that_offers_the_owners_posts_apart_is_version_three_test() {
  let apart =
    state.State(..holding(Some("small")), offering: state.OwnerPostsFirst)
  assert project_retention.layout_of(apart) == WithOwnerPostsApart
  let text = project_retention.encode(document(WithOwnerPostsApart))
  assert string.starts_with(text, "{\"v\":3,")
  assert project_retention.decode(text) == Ok(document(WithOwnerPostsApart))
}

pub fn a_state_that_keeps_news_is_version_four_test() {
  let assert Ok(#(heard, _)) =
    engine.apply(holding(Some("small")), event.RouterHears)
    as "the rule starts"
  assert project_retention.layout_of(heard) == WithNews
  let text = project_retention.encode(document(WithNews))
  assert string.starts_with(text, "{\"v\":4,")
  assert project_retention.decode(text) == Ok(document(WithNews))
}

pub fn a_version_this_build_does_not_know_is_refused_test() {
  let text = project_retention.encode(document(WithOwnerPostsApart))
  let future = string.replace(text, "{\"v\":3,", "{\"v\":5,")
  assert future != text
  let assert Error(_) = project_retention.decode(future)
  Nil
}

// A snapshot from before the conversation has no `said`, and still reads.
pub fn the_conversation_is_kept_and_an_older_document_reads_without_it_test() {
  let said = [
    project_conversation.Changed(9, 30, "t-c1", "ended/merged"),
    project_conversation.Replied(7, 20, "c1", "Nothing is left.", event.Tells),
    project_conversation.Replied(8, 20, "c1", "Which one?", event.Asks),
    project_conversation.Wrote(
      6,
      20,
      "say-6",
      "Ship it?",
      Some("t-c1"),
      event.Asks,
      ["Yes"],
      None,
    ),
  ]
  let document =
    project_retention.Document(..document(WithOwnerPostsApart), said:)
  let text = project_retention.encode(document)
  assert project_retention.decode(text) == Ok(document)

  // A reply from before it was kept whether one asks reads as one that doesn't.
  let kept = "\"text\":\"Nothing is left.\""
  let unsaid = string.replace(text, kept <> ",\"asks\":false", kept)
  assert unsaid != text
  assert project_retention.decode(unsaid) == Ok(document)

  let assert Ok(#(before, _)) = string.split_once(text, ",\"said\":")
  assert project_retention.decode(before <> "}")
    == Ok(project_retention.Document(..document, said: []))
}

// The queued replies of a snapshot are cut to the newest hundred, and an answer
// must not go with them, so it is kept with the conversation instead.
pub fn an_answer_is_not_among_the_queued_replies_of_a_snapshot_test() {
  let line = fn(purpose) {
    project_records.encode_record(project_records.ReplyQueued(
      "c1",
      purpose,
      "words",
    ))
  }
  assert project_retention.select_records(
      [line("answer"), line("clarify")],
      holding(None),
    )
    == [line("clarify")]
}
