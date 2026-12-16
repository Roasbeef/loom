//// Which stored records stand behind one card of a session's insights, and how
//// `insights.source` shows them (protocol-change/135, section 7).
////
//// A card names its sources by an id: a fact `f<n>`, a claim `c<n>`, an answer
//// `a:<ask>`, or a line of the brief `b<at>.<section letter><index>`. This
//// module turns the id into the entry ids of the records behind it, using only
//// what the session's store holds, and then picks those records out of what
//// the renderer made of the lineage. The caller renders with the mask of the
//// moment of the request, so a secret added to the daemon's configuration since
//// the facts were stored is hidden here too.
////
//// ## Flow
////
//// `wanted` → `fact_wanted` → `line_wanted` → `sources`
////
//// 1. `wanted` finds the id among the stored facts, claims, answers and the
////    brief's lines, and names the entry ids of at most four cited records,
////    and for a claim the agent message it accepts.
//// 2. `sources` keeps the rendered records with those ids, in the order the
////    ids were named, and says who wrote each and whether its text was cut.
////
//// A session that holds no record of any wanted id, because a rewind took the
//// branch away from them, has no sources to show. The record is gone, and
//// `sources` says so rather than showing an empty list that reads as "nothing
//// was cited".
////
//// ## What is not here
////
//// Nothing reads a store or a branch. The caller gives the stored cells, the
//// answers it chose from the asks (`asked.of`), and the rendered lineage, so
//// that this module stays pure and runs on either target.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/insight/assemble.{type Chosen}
import session_view/insight/brief.{type Brief, type Section}
import session_view/insight/fact.{type Claim, type Fact}
import session_view/insight/render.{type Label, type Rendered}
import session_view/insight/reply

/// The most records a card cites that `insights.source` shows. A claim's
/// accepted agent message is shown beside them.
pub const cited_most = 4

/// What the session's store holds that an id can name.
pub type Stored {
  Stored(
    /// The stored brief, when there is one.
    brief: Option(Brief),
    /// Every stored fact.
    facts: List(Fact),
    /// Every stored claim.
    claims: List(Claim),
    /// The answers of the asks on the lineage, each with the message that
    /// delivered it.
    answers: List(Chosen),
  )
}

/// The entry ids behind one card.
pub type Wanted {
  Wanted(
    /// The cited records, at most `cited_most`, in the order they were named.
    cited: List(String),
    /// The agent message a claim accepts, when the card is a claim that does.
    accepted: Option(String),
  )
}

/// The entry ids behind `id`, or nothing when the stored insights hold no such
/// fact, claim, answer or line.
///
/// ## Examples
///
/// ```gleam
/// let none = source.Stored(None, [], [], [])
/// assert source.wanted(none, "f1") == Error(Nil)
/// ```
pub fn wanted(stored: Stored, id: String) -> Result(Wanted, Nil) {
  case string.first(id) {
    Ok("f") -> fact_wanted(stored, id)
    Ok("c") -> claim_wanted(stored, id)
    Ok("a") -> answer_wanted(stored, id)
    Ok("b") -> line_wanted(stored, id)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// A fact's own cites.
fn fact_wanted(stored: Stored, id: String) -> Result(Wanted, Nil) {
  list.find(stored.facts, fn(one) { "f" <> int.to_string(one.n) == id })
  |> result.map(fn(one) { named(one.cites, None) })
}

/// The message a claim was made from, and the agent message it accepts.
fn claim_wanted(stored: Stored, id: String) -> Result(Wanted, Nil) {
  list.find(stored.claims, fn(one) { "c" <> int.to_string(one.n) == id })
  |> result.map(fn(one) {
    named([one.message], option.map(one.accepts, fn(accepts) { accepts.entry }))
  })
}

/// The message that delivered an answer.
fn answer_wanted(stored: Stored, id: String) -> Result(Wanted, Nil) {
  list.find(stored.answers, fn(one) { "a:" <> one.ask == id })
  |> result.map(fn(one) { named([one.message], None) })
}

/// The cites of the facts a brief line cites, each entry once.
fn line_wanted(stored: Stored, id: String) -> Result(Wanted, Nil) {
  use written <- result.try(option.to_result(stored.brief, Nil))
  use line <- result.map(line_named(written, id))

  let entries =
    list.flat_map(line.cites, fn(n) {
      list.find(stored.facts, fn(one) { one.n == n })
      |> result.map(fn(one) { one.cites })
      |> result.unwrap([])
    })

  named(entries, None)
}

/// The line of the brief that `id` names.
fn line_named(written: Brief, id: String) -> Result(brief.Line, Nil) {
  let sections = [
    brief.Where,
    brief.Decisions,
    brief.Results,
    brief.Open,
    brief.Changes,
  ]

  list.find_map(sections, fn(section) {
    list.index_map(brief.lines(written, section), fn(line, position) {
      #(line_key(written, section, position + 1), line)
    })
    |> list.find(fn(pair) { pair.0 == id })
    |> result.map(fn(pair) { pair.1 })
  })
}

/// The id of a line: the brief's time, the section's letter and the line's
/// place from 1, as `card.ref_key` writes it.
fn line_key(written: Brief, section: Section, index: Int) -> String {
  "b"
  <> int.to_string(written.at)
  <> "."
  <> section_letter(section)
  <> int.to_string(index)
}

/// The letter of a section in a line's id.
fn section_letter(section: Section) -> String {
  case section {
    brief.Where -> "w"
    brief.Decisions -> "d"
    brief.Results -> "r"
    brief.Open -> "o"
    brief.Changes -> "c"
  }
}

/// A list of entry ids as the wanted records: each once, and the first
/// `cited_most` of them.
fn named(entries: List(String), accepted: Option(String)) -> Wanted {
  Wanted(cited: list.unique(entries) |> list.take(cited_most), accepted:)
}

/// The wanted records as `insights.source` shows them, picked from the rendered
/// lineage. A record the lineage no longer holds is left out, and nothing is
/// left to show when none of them remains.
///
/// ## Examples
///
/// ```gleam
/// let wants = source.Wanted(["e1"], None)
/// assert source.sources(wants, []) == Error(Nil)
/// ```
pub fn sources(
  wants: Wanted,
  rendered: List(Rendered),
) -> Result(List(reply.Record), Nil) {
  // The accepted message is shown after the cited ones, once.
  let ids = case wants.accepted {
    Some(entry) -> list.append(wants.cited, [entry]) |> list.unique
    None -> wants.cited
  }

  let found =
    list.filter_map(ids, fn(entry) {
      list.find(rendered, fn(one) { one.id == entry })
      |> result.map(record_of)
    })

  // No record found means the branch no longer holds any of them.
  case found {
    [] -> Error(Nil)
    [_, ..] -> Ok(found)
  }
}

/// One rendered record as the reply shows it.
fn record_of(one: Rendered) -> reply.Record {
  reply.Record(
    entry: one.id,
    seq: Some(one.seq),
    at: Some(one.ts),
    by: role_of(one.label),
    name: name_of(one.label),
    text: one.text,
    clipped: clip_of(one.text),
  )
}

/// Who wrote a record, as the reply names the kinds of author.
fn role_of(label: Label) -> reply.Role {
  case label {
    render.Person(..) -> reply.PersonRole
    render.Agent -> reply.AgentRole
    render.SubagentReport | render.AgentNotes -> reply.SubagentRole
    render.ToolResult(..) -> reply.ToolRole
    render.Advisor
    | render.PeerSession
    | render.OtherStrand
    | render.OutsideTrigger
    | render.HarnessOrUnknown
    | render.Harness -> reply.HarnessRole
  }
}

/// The name of a person, and nothing for any other author.
fn name_of(label: Label) -> Option(String) {
  case label {
    render.Person(name:, ..) -> Some(name)
    render.Agent
    | render.Advisor
    | render.PeerSession
    | render.OtherStrand
    | render.OutsideTrigger
    | render.HarnessOrUnknown
    | render.Harness
    | render.SubagentReport
    | render.AgentNotes
    | render.ToolResult(..) -> None
  }
}

/// Whether the renderer cut a text, which it marks where it did.
fn clip_of(text: String) -> reply.Clip {
  case string.contains(text, render.clip_marker) {
    True -> reply.Cut
    False -> reply.Complete
  }
}
