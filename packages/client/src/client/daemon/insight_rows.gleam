//// The rows of `sessions.insight_cards` and the card ids of one session, built
//// from the catalogue's stored copy (protocol-change/135, sections 7 and 8).
////
//// A saved copy holds the projection of a session's insights and not the cards,
//// because a card's age depends on the reader's mark. This module reads one
//// copy, builds the cards for one reader and fits them into a row. It asks no
//// session, decides nothing about who may read, and keeps nothing between two
//// calls, so one view is in memory at a time.
////
//// ## Flow
////
//// `row_of` → `built_of` → `place_of`, then `extras_of`
////
//// 1. `row_of` answers one held session. A session with no copy, and a copy
////    with no view (the catalogue writes none for the stopped states), is a row
////    with no cards.
//// 2. `built_of` decodes the stored view and builds the cards for the reader. A
////    view that cannot be read gives no cards and the failed status, never a
////    partial list, so no row offers a mark over cards the reader did not see.
//// 3. `extras_of` gives each card its author, when the card names one, and the
////    reader's own line mark of the copy's generation.
//// 4. `card_ids` is the same build for a reader with no mark, for the check
////    that a card a reader marks is in the current view.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import session_view/insight/card
import session_view/insight/copy
import session_view/insight/input.{type Principal}
import session_view/insight/mark
import session_view/insight/read
import session_view/insight/reply
import storage/insights

/// A reader's stored caught-up mark when it applies to the copy: one made on the
/// copy's generation and lineage. A mark of any other point is a mark the reader
/// no longer has.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.valid_mark(row, None) == None
/// ```
pub fn valid_mark(
  row: insights.Row,
  stored: Option(insights.CaughtUp),
) -> Option(insights.CaughtUp) {
  case stored {
    Some(held)
      if held.generation == row.generation && held.lineage == row.lineage
    -> stored
    Some(_) | None -> None
  }
}

/// Where a reader stands against a copy. A stored mark that does not apply was
/// reset by a rewind, and a reader with no stored mark never marked.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.place_of(row, None) == mark.NoMark
/// ```
pub fn place_of(
  row: insights.Row,
  stored: Option(insights.CaughtUp),
) -> mark.Place {
  case valid_mark(row, stored), stored {
    Some(held), _ -> mark.Marked(mark.Mark(held.seq, held.brief))
    None, Some(_) -> mark.Rewound
    None, None -> mark.NoMark
  }
}

/// Whether a rewind reset the reader's stored mark: the mark is of the copy's
/// generation and of another lineage. A mark of another generation is not a
/// rewind, because a new generation starts the reader's marks over, and a
/// reader with no mark was never reset. It reads the same stored mark that
/// `place_of` does, so one read of the reader's mark gives both.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.reset_of(row, None) == None
/// ```
pub fn reset_of(
  row: insights.Row,
  stored: Option(insights.CaughtUp),
) -> Option(reply.Reset) {
  case stored {
    Some(held)
      if held.generation == row.generation && held.lineage != row.lineage
    -> Some(reply.Rewind)
    Some(_) | None -> None
  }
}

/// The view token of a stored row, `<generation>.<lineage>.<revision>.<nonce>`.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.token(row) == "1.1.5." <> row.nonce
/// ```
pub fn token(row: insights.Row) -> String {
  int.to_string(row.generation)
  <> "."
  <> int.to_string(row.lineage)
  <> "."
  <> int.to_string(row.revision)
  <> "."
  <> row.nonce
}

/// The catalogue's status as the reply's.
///
/// ## Examples
///
/// ```gleam
/// assert insight_rows.status_of(insights.Off) == reply.Off
/// ```
pub fn status_of(status: insights.Status) -> reply.Status {
  case status {
    insights.Current -> reply.Current
    insights.Behind -> reply.Behind
    insights.Working -> reply.Working
    insights.Off -> reply.Off
    insights.NoRoute -> reply.NoRoute
    insights.Consent -> reply.Consent
    insights.Budget -> reply.Budget
    insights.Limit -> reply.Limit
    insights.Failed -> reply.Failed
    insights.TooLarge -> reply.TooLarge
    insights.NotRead -> reply.NotRead
  }
}

/// The row of one session the reader holds, from its stored copy and the
/// reader's own line marks. The caller has already decided that the reader may
/// see the session.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.row_of("s1", None, [], reader).status == reply.NotRead
/// ```
pub fn row_of(
  session: String,
  stored: Option(insights.ViewRead),
  marks: List(insights.LineMark),
  reader: Principal,
) -> reply.Row {
  case stored {
    // A held session with no copy has not been read.
    None -> bare(session, reply.NotRead, "", None, None, None)
    Some(found) -> copied(session, found, marks, reader)
  }
}

/// The row of a session that has a copy.
fn copied(
  session: String,
  found: insights.ViewRead,
  marks: List(insights.LineMark),
  reader: Principal,
) -> reply.Row {
  let row = found.row
  let view = token(row)
  let held = option.map(valid_mark(row, found.caught_up), as_mark)
  let reset = reset_of(row, found.caught_up)
  let covered =
    option.map(row.covers, fn(covers) { reply.Stamp(covers.seq, covers.at) })

  // The catalogue writes no view for the states in which nothing is kept, and
  // the status says why.
  case found.view {
    "" -> bare(session, status_of(row.status), view, covered, held, reset)
    text ->
      case built_of(text, reader, place_of(row, found.caught_up)) {
        // A view that cannot be read gives no card at all.
        Error(Nil) -> bare(session, reply.Failed, view, covered, held, reset)
        Ok(built) ->
          reply.Row(
            ..reply.build_row(reply.Given(
              session:,
              status: status_of(row.status),
              view:,
              mark: held,
              built:,
              reader:,
              extras: extras_of(reader, row, marks),
            )),
            reset:,
          )
      }
  }
}

/// A stored mark as a reply writes it.
fn as_mark(held: insights.CaughtUp) -> reply.Mark {
  reply.Mark(held.seq, held.brief, held.at)
}

/// A row with no card, which offers nothing to mark.
fn bare(
  session: String,
  status: reply.Status,
  view: String,
  covers_to: Option(reply.Stamp),
  held: Option(reply.Mark),
  reset: Option(reply.Reset),
) -> reply.Row {
  reply.Row(
    session:,
    status:,
    view:,
    covers_to:,
    mark: held,
    mark_to: None,
    cards: [],
    left: [],
    reset:,
  )
}

/// The cards of a stored view for a reader, or nothing when the view cannot be
/// read whole.
fn built_of(
  view: String,
  reader: Principal,
  place: mark.Place,
) -> Result(card.Built, Nil) {
  use decoded <- result.try(copy.decode_view(view) |> result.replace_error(Nil))
  use given <- result.map(read.input_of(decoded) |> result.replace_error(Nil))
  card.build(given, reader, place)
}

/// What each card carries besides its own fields: its author when it names one,
/// and the reader's mark on it when the mark is of the copy's generation. The
/// copy holds no references, so none are sent.
fn extras_of(
  reader: Principal,
  row: insights.Row,
  marks: List(insights.LineMark),
) -> fn(card.Card) -> reply.Extras {
  let own = current_marks(row, marks)

  fn(one) {
    let key = card.ref_key(card.ref(one))

    reply.Extras(
      by: reply.by_of(one, reader),
      refs: [],
      mark: option.from_result(dict.get(own, key)),
    )
  }
}

/// The reader's marks of the copy's generation, by card id. A card id of an
/// older generation can be used again for another card.
fn current_marks(
  row: insights.Row,
  marks: List(insights.LineMark),
) -> Dict(String, reply.LineMark) {
  marks
  |> list.filter(fn(one) { one.generation == row.generation })
  |> list.map(fn(one) { #(one.card_id, line_mark(one.mark)) })
  |> dict.from_list
}

/// A stored mark word as the reply's.
fn line_mark(stored: insights.Mark) -> reply.LineMark {
  case stored {
    insights.Useful -> reply.Useful
    insights.Noise -> reply.Noise
    insights.Wrong -> reply.Wrong
  }
}

/// The ids of every card of a stored view, or nothing when it cannot be read.
///
/// ## Examples
///
/// ```gleam
/// // insight_rows.card_ids("not a view", reader) == Error(Nil)
/// ```
pub fn card_ids(view: String, reader: Principal) -> Result(List(String), Nil) {
  use built <- result.map(built_of(view, reader, mark.NoMark))
  list.map(built.cards, fn(one) { card.ref_key(card.ref(one)) })
}
