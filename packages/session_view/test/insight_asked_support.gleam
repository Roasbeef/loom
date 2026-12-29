//// Builders for the ask-answer tests: stored asks, answered asks and the
//// messages that deliver an answer or only look like one. This module has no
//// `_test` suffix, so the test runner does not treat it as a suite.

import core/attention.{
  type Ask, type Value, Alternative, Anchor, Answer, Answered, Ask, AskOpen,
  Choice, Confirm, Header, Plain, Question,
}
import core/clock
import core/ids
import gleam/option.{None}
import insight_support as base
import session_view/insight/record.{type Record}

/// The id the single-ask tests use.
pub const id = "ask-0123456789"

fn operation() -> ids.OpId {
  let #(made, _) = ids.mint_op(ids.generator(clock.fixed(at: 5), seed: 9))
  made
}

/// An option with no note.
pub fn option(label: String) -> attention.Alternative {
  Alternative(label:, note: None, emphasis: Plain)
}

/// An open ask with these questions.
pub fn ask_of(ask_id: String, questions: List(attention.Question)) -> Ask {
  Ask(
    header: Header(
      id: ask_id,
      created_at: 1_790_000_000_000,
      routing: attention.ToOwner,
      anchor: Anchor(operation: operation(), step_id: "s", source_index: 0),
      strand: "main",
      parents: [],
    ),
    why: None,
    questions:,
    state: AskOpen,
    machine: None,
  )
}

/// An open ask with a confirm and a choice of `a`, `b` and `c`.
pub fn ask(ask_id: String) -> Ask {
  ask_of(ask_id, [
    Question("q1", "Retry?", Confirm, []),
    Question("q2", "Branch?", Choice, [option("a"), option("b"), option("c")]),
  ])
}

/// The ask, answered by principal `by` with these values.
pub fn answered(one: Ask, values: List(#(String, Value)), by: String) -> Ask {
  Ask(
    ..one,
    state: Answered(at: 1_790_000_100_000, answer: Answer(values:, by:)),
  )
}

/// A user message from a human origin with these text blocks.
pub fn said(
  i: Int,
  principal: String,
  name: String,
  blocks: List(String),
) -> Record {
  base.at(i, record.Said(record.Human(principal, name), blocks))
}

/// The delivery of `text` by principal `by`, named Amy.
pub fn delivery(i: Int, by: String, text: String) -> Record {
  said(i, by, "Amy", [text])
}

/// The strand every ask here is made on, and the lineage that is read.
pub const main = "main"

/// The same ask, made by another strand.
pub fn on(one: Ask, strand: String) -> Ask {
  Ask(..one, header: Header(..one.header, strand:))
}

/// The same ask, routed to a strand and not to the owner.
pub fn routed(one: Ask, name: String) -> Ask {
  Ask(..one, header: Header(..one.header, routing: attention.ToStrand(name:)))
}
