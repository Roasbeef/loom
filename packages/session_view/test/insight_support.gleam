//// Builders shared by the insight tests.
////
//// They make `Record` values directly, with no entry ids to mint, so the
//// properties built on them run on the JavaScript target as well. This module
//// has no `_test` suffix, so the test runner does not treat it as a suite.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import session_view/insight/answer
import session_view/insight/fact
import session_view/insight/mask
import session_view/insight/record.{type Record}
import session_view/insight/render
import session_view/insight/state

/// 2026-11-30 14:40 UTC.
pub const base_ms = 1_796_049_600_000

/// A record at position `i`, one minute after the one before.
pub fn at(i: Int, body: record.Body) -> Record {
  record.Record(
    id: "e" <> int.to_string(i),
    parent: case i {
      1 -> None
      _ -> Some("e" <> int.to_string(i - 1))
    },
    seq: i,
    ts: base_ms + i * 60_000,
    body: body,
  )
}

/// A message from a human principal named `name`.
pub fn person(i: Int, name: String, text: String) -> Record {
  at(i, record.Said(record.Human("principal-" <> name, name), [text]))
}

/// A message with no origin.
pub fn unknown(i: Int, text: String) -> Record {
  at(i, record.Said(record.Unknown(record.PlainFrame), [text]))
}

/// A message with no origin that the harness framed.
pub fn framed(i: Int, frame: record.Frame, text: String) -> Record {
  at(i, record.Said(record.Unknown(frame), [text]))
}

/// A message from a source other than a person.
pub fn from(i: Int, source: record.Source, text: String) -> Record {
  at(i, record.Said(source, [text]))
}

/// An agent response with prose and no calls.
pub fn agent(i: Int, text: String) -> Record {
  at(i, record.Responded(text, [], None))
}

/// An agent response with calls.
pub fn calling(i: Int, text: String, calls: List(record.Call)) -> Record {
  at(i, record.Responded(text, calls, None))
}

/// A response that stopped with an error.
pub fn failed(i: Int) -> Record {
  at(i, record.Responded("", [], Some("rate limited")))
}

/// A successful tool result.
pub fn result(i: Int, tool: String, text: String) -> Record {
  at(i, record.Returned(tool, text, record.Succeeded))
}

/// A failed tool result.
pub fn error_result(i: Int, tool: String, text: String) -> Record {
  at(i, record.Returned(tool, text, record.Failed))
}

/// The mask of a request that holds no secret values: the shape rules only.
pub fn sending() -> mask.Sending {
  let assert Ok(on) = mask.sending([], None, [])
    as "no values are never refused"

  on
}

/// Renders records into parts with the default mask.
pub fn parts(records: List(Record)) -> List(render.Part) {
  render.parts(records, None, sending())
}

/// All rendered records of all parts.
pub fn rendered(records: List(Record)) -> List(render.Rendered) {
  list.flat_map(parts(records), fn(part) { part.records })
}

/// The one part of a short lineage.
pub fn one_part(records: List(Record)) -> render.Part {
  case parts(records) {
    [part] -> part
    _ -> render.Part(0, [], 0, render.Trailing)
  }
}

/// The text of a rendered record by entry id, or the empty string.
pub fn text_of(records: List(Record), id: String) -> String {
  case list.find(rendered(records), fn(one) { one.id == id }) {
    Ok(one) -> one.text
    Error(Nil) -> ""
  }
}

/// A fact item with a quote and cites, for building model answers.
pub fn fact_item(
  kind: String,
  text: String,
  cites: List(String),
  quote: String,
) -> answer.FactItem {
  answer.FactItem(
    kind:,
    text:,
    why: None,
    cites:,
    quote:,
    links: [],
    bad_links: 0,
  )
}

/// A claim item.
pub fn claim_item(
  act: String,
  text: String,
  message: String,
  quote: String,
  accepts: Option(String),
) -> answer.ClaimItem {
  answer.ClaimItem(act:, text:, message:, quote:, accepts:)
}

/// A stored fact for state and brief tests.
pub fn stored(
  n: Int,
  kind: fact.Kind,
  basis: fact.Basis,
  cites: List(String),
  links: List(fact.Link),
) -> fact.Fact {
  fact.Fact(
    n: n,
    kind: kind,
    says: fact.Says("fact " <> int.to_string(n), None),
    basis: basis,
    cites: cites,
    quote: "quote number " <> int.to_string(n),
    links: links,
    at: base_ms + n * 1000,
  )
}

/// A derived fact with a standing.
pub fn derived(one: fact.Fact, standing: state.Standing) -> state.Derived {
  state.Derived(one, standing)
}

/// The numbers 1 to `n`.
pub fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { i + 1 })
}
