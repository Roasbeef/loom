//// The catalogue's copy of a session's insights, made from the stored cells
//// and the branch (protocol-change/135, sections 5 and 6).
////
//// ## Flow
////
//// `copy_of` → `stored_of` → `view` → `cards`
////
//// 1. `copy_of` turns one status, the cells and the branch into the row the
////    registry keeps.
//// 2. `stored_of` gathers what the cards are assembled from, and masks the
////    one part of it that is taken from the session's text outside a request:
////    the answers to asks.
//// 3. `view` is the projection of section 6, with the time each open fact was
////    last shown to the model.
//// 4. `cards` is the column of one entry for each card, which the heads read
////    counts without reading the view.
////
//// A view that cannot be assembled is a copy of status failed with no view
//// and no cards, and one over its size limit is too large: never a partial
//// copy. A caller with no mask, because the secret values were refused, gets
//// a copy of its status with nothing in it.
////
//// The budget members of the view are zero: the spending budget was removed
//// (protocol-change/135, the addendum of 2026-12-03).

import client/session_insight/control.{type Control}
import client/session_insight/store.{type Cells}
import client/session_insight/survey.{type Branch}
import core/attention
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/insight/asked
import session_view/insight/assemble
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/codec
import session_view/insight/copy
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/mask
import session_view/insight/progress
import session_view/insight/read
import session_view/insight/render
import session_view/insight/state
import storage/insights

/// The principal the cards column is built for. An entry of the column holds
/// no reader, so any non-empty id gives the same column.
const column_reader = "insight-column"

/// What the copy is of.
pub type Of {
  Of(
    /// The cells.
    cells: Cells,
    /// The branch.
    branch: Branch,
    /// The stored asks.
    asks: List(attention.Ask),
    /// The mask requests are built under.
    mask: mask.Sending,
    /// When the copy is written, in Unix milliseconds.
    now: Int,
  )
}

/// The copy of a session at a status.
///
/// ## Examples
///
/// ```gleam
/// // projection.copy_of(of, insights.Current)
/// ```
pub fn copy_of(of: Of, status: insights.Status) -> insights.Copy {
  let covers = covers_of(of)
  let model = option.map(of.cells.brief, fn(at) { at.value.model })
  let bare = insights.Copy(..empty(of.cells, status, of.now), covers:, model:)
  let counted =
    insights.Copy(..bare, newer_records: newer_than(of.branch, covers))

  // A view that cannot be made leaves only the status.
  case content(of) {
    Ok(#(view, cards)) -> insights.Copy(..counted, view:, cards:)
    Error(why) -> insights.Copy(..counted, status: why, covers: None)
  }
}

/// A copy of a status with nothing in it: no covered point, no cards and no
/// view. It is what a session whose text cannot be masked shows.
///
/// ## Examples
///
/// ```gleam
/// // projection.empty(cells, insights.Failed, now)
/// ```
pub fn empty(cells: Cells, status: insights.Status, now: Int) -> insights.Copy {
  // A session with no control cell has no counters yet.
  let #(generation, lineage) = case cells.control {
    Some(at) -> #(at.value.generation, at.value.lineage)
    None -> #(0, 0)
  }

  blank(generation, lineage, status, now)
}

/// The copy of a session that is switched off, made without reading its
/// branch: the last copy this machine sent, marked off, so its cards stay, or
/// with nothing in it when the machine has sent none since it started. A last
/// copy of an earlier generation is not kept: "Delete insights" raised the
/// generation, and its cards must not come back.
///
/// ## Examples
///
/// ```gleam
/// // projection.off(cell, option.None, now).status == insights.Off
/// ```
pub fn off(
  cell: Control,
  last: Option(insights.Copy),
  now: Int,
) -> insights.Copy {
  case last {
    Some(held) if held.generation == cell.generation ->
      insights.Copy(
        ..held,
        generation: cell.generation,
        lineage: cell.lineage,
        status: insights.Off,
        written_at: now,
      )
    Some(_) | None -> blank(cell.generation, cell.lineage, insights.Off, now)
  }
}

/// A copy with nothing in it at a point.
fn blank(
  generation: Int,
  lineage: Int,
  status: insights.Status,
  now: Int,
) -> insights.Copy {
  insights.Copy(
    generation:,
    lineage:,
    status:,
    covers: None,
    newer_records: 0,
    records_at: now,
    model: None,
    written_at: now,
    cards: "",
    view: "",
  )
}

/// The view and cards texts, or the status that says why there are none.
fn content(of: Of) -> Result(#(String, String), insights.Status) {
  let stored = stored_of(of)
  use view <- result.try(view(of, stored))
  use text <- result.try(
    copy.encode_view(view) |> result.map_error(view_refusal),
  )
  use cards <- result.map(cards(stored))

  #(text, cards)
}

/// Why a view cannot be written: over its limit, or anything else.
fn view_refusal(refusal: codec.Refusal) -> insights.Status {
  case refusal {
    codec.TooLarge(_) -> insights.TooLarge
    codec.Unreadable
    | codec.NotAnObject
    | codec.Missing(_)
    | codec.Wrong(_)
    | codec.UnknownVersion(_)
    | codec.TooLong(_) -> insights.Failed
  }
}

/// The projection of section 6, with each open fact's last showing and the
/// zero budget.
fn view(of: Of, stored: assemble.Stored) -> Result(copy.View, insights.Status) {
  use built <- result.map(
    read.view_of(stored) |> result.replace_error(insights.Failed),
  )
  let unseen = unseen_of(of.cells)
  let open =
    list.map(built.open, fn(one) {
      copy.Open(
        ..one,
        unseen_since: option.from_result(dict.get(unseen, one.n)),
      )
    })

  copy.View(..built, open:)
}

/// When each fact the model no longer sees was last shown.
fn unseen_of(cells: Cells) -> Dict(Int, Int) {
  case cells.progress {
    None -> dict.new()
    Some(at) ->
      list.fold(at.value.unseen, dict.new(), fn(table, one) {
        dict.insert(table, one.fact, one.since)
      })
  }
}

/// The cards column: one entry for each card of the view.
fn cards(stored: assemble.Stored) -> Result(String, insights.Status) {
  use given <- result.try(
    assemble.assemble(stored) |> result.replace_error(insights.Failed),
  )
  use reader <- result.try(
    input.principal(column_reader) |> result.replace_error(insights.Failed),
  )
  let built = card.build(given, reader, mark.NoMark)
  let entries =
    list.filter_map(built.cards, fn(one) {
      copy.entry_of_card(one) |> option.to_result(Nil)
    })

  copy.encode_cards(entries) |> result.replace_error(insights.TooLarge)
}

/// What the cards are assembled from.
fn stored_of(of: Of) -> assemble.Stored {
  // A session with no state cell has read nothing.
  let progress = case of.cells.progress {
    Some(at) -> at.value
    None -> progress.start()
  }

  let chosen = asked.of(of.asks, of.branch.records, strand: "main").chosen

  assemble.Stored(
    brief: option.map(of.cells.brief, fn(at) { at.value }),
    facts: of.cells.facts,
    claims: of.cells.claims,
    answers: list.map(chosen, masked(_, of.mask)),
    gaps: progress.gaps,
    harness: state.counts(of.branch.records),
    lineage: of.branch.walked,
    stamps: list.map(of.branch.records, fn(one) {
      assemble.Stamp(one.id, one.seq, one.ts)
    }),
    known: of.branch.known,
    authors: authors(of),
  )
}

/// An answer's words come from the stored ask and not from a rendered record,
/// so they are masked here before they reach a copy or a reader.
fn masked(answer: assemble.Chosen, on: mask.Sending) -> assemble.Chosen {
  let clean = mask.text(mask.policy_of(on), _)

  assemble.Chosen(
    ..answer,
    name: clean(answer.name),
    question: clean(answer.question),
    answer: clean(answer.answer),
  )
}

/// Who wrote each worded fact's quote, from the records as rendered.
fn authors(of: Of) -> Dict(Int, fact.Author) {
  let rendered =
    render.parts(of.branch.records, None, of.mask)
    |> list.flat_map(fn(part) { part.records })
    |> list.fold(dict.new(), fn(table, one) { dict.insert(table, one.id, one) })

  list.fold(of.cells.facts, dict.new(), fn(table, one) {
    let cited = list.filter_map(one.cites, fn(id) { dict.get(rendered, id) })

    // A fact whose cited records share no author names none.
    case copy.shared_author(cited, one.quote) {
      Some(author) -> dict.insert(table, one.n, author)
      None -> table
    }
  })
}

/// The point the brief covers on this branch, with its number.
fn covers_of(of: Of) -> Option(insights.Covers) {
  use at <- option.then(of.cells.brief)
  use point <- option.map(brief.covers_to(at.value, of.branch.walked))

  insights.Covers(
    entry: point.entry,
    seq: point.seq,
    at: point.at,
    brief: at.value.number,
  )
}

/// How many records are newer than the covered point.
fn newer_than(branch: Branch, covers: Option(insights.Covers)) -> Int {
  case covers {
    None -> list.length(branch.records)
    Some(point) -> list.count(branch.records, fn(one) { one.seq > point.seq })
  }
}

/// A short account of a copy that changes only when the row would, used to
/// skip a write that would change nothing but its times.
///
/// ## Examples
///
/// ```gleam
/// // projection.signature(copy) == projection.signature(copy)
/// ```
pub fn signature(of: insights.Copy) -> String {
  string.inspect(insights.Copy(..of, records_at: 0, written_at: 0))
}
