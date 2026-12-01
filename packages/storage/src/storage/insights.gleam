//// The catalogue's saved copy of a session's insights, each reader's place in
//// it, and each reader's marks on lines (protocol-change/135, catalogue
//// version 25).
////
//// The copy is derived data. The session's own store holds the facts, and the
//// machine that reads them writes the copy afterwards, so the copy can lag and
//// a failed write costs only a later rewrite. This module owns what the
//// catalogue keeps: the guarded upsert of the copy, the reader's caught-up
//// mark, the reader's line marks, and the reads that serve them. It treats
//// `view` and `cards` as opaque text that the caller has already encoded. It
//// checks their sizes, keys and guards and never parses them, so no encoding
//// or decoding happens in the registry's turn.
////
//// ## Flow
////
//// `write_copy` → `press` → `mark` → `erase` → `heads` → `read_view`
////
//// 1. `write_copy` stores a copy after the session's store has committed. A
////    copy from an older `(generation, lineage)` is refused, and a copy over a
////    size limit is stored as the too-large state by the same call.
//// 2. `press` records that a reader has seen everything up to the copy's
////    newest brief, capped at what the copy covers and never moving a mark
////    back.
//// 3. `mark` sets, replaces or clears a reader's mark on one card.
//// 4. `erase` is the cleanup after "Delete insights": a stub copy of the new
////    generation, with every reader's marks and caught-up marks removed.
//// 5. `heads` reads the columns of up to 24 copies, `read_view` reads one raw
////    view, `read_press_state` the narrow columns a press needs, and `marks`
////    one reader's marks on one session.
////
//// Deleting a session, moving it away and importing it remove these rows in
//// `storage/catalogue`, in the same transaction as the custody change.
////
//// ## Who may call
////
//// Every read, press and mark takes a `Held`, a value that names one reader
//// and one session and can be built only from the `access.Authority` that
//// `access.authorization` returned. The module decides nothing about access.
//// The type exists so that the caller must have asked first: there is no
//// function here that reads a session from a bare session id. A caller that
//// filters its request to the sessions it holds before it builds any `Held`
//// never reads what it may not. The copy writers (`write_copy`, `erase`) are
//// the daemon's own and take a session id.
////
//// ## Why concurrent writers are safe
////
//// One connection owns the catalogue, and every write here is one statement
//// or one `BEGIN IMMEDIATE` transaction, so SQLite's write lock orders them.
//// Two presses by two readers touch two rows. Two presses by one reader are
//// applied one after the other, each reading the row the first left, and each
//// stored value is the larger of the old one and the capped request, so the
//// order cannot matter. A press racing a copy write sees the copy before or
//// after it. Before, the press is capped at the older copy and then the new
//// copy can only have the same or a higher `(generation, lineage)`: the mark
//// either still applies or is at an older point and no longer applies. After,
//// the press is capped at the new copy, or refused as `StaleView` if the new
//// copy has a newer point. In no order does a mark cover more than the copy it
//// was capped at, and the copy write never reads a mark.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import storage/access
import storage/catalogue.{type Catalogue}
import storage/sql

/// The hard limit on a stored `view`, in bytes. The column enforces it too.
pub const view_limit = 10_485_760

/// The hard limit on a stored `cards` column, in bytes.
pub const cards_limit = 98_304

/// The most line marks one reader keeps on one session. A new mark past this
/// replaces the reader's oldest.
pub const marks_limit = 2000

/// The most sessions one `heads` read or one `press` batch takes.
pub const batch_limit = 24

/// The machine's status for a session's insights. The copy stores it as text.
pub type Status {
  Current
  Behind
  Working
  Off
  NoRoute
  Consent
  Budget
  Limit
  Failed
  TooLarge
  NotRead
}

/// The point a copy's brief covers: the newest record it read, when that
/// record was made, and the brief's number.
pub type Covers {
  Covers(
    /// The entry id of the record.
    entry: String,
    /// The record's store sequence.
    seq: Int,
    /// The record's time, in Unix milliseconds.
    at: Int,
    /// The brief's number, at least 1.
    brief: Int,
  )
}

/// What the machine asks the catalogue to keep for one session. `cards` and
/// `view` are already encoded; this module never parses them.
pub type Copy {
  Copy(
    /// Raised by "Delete insights". A copy of an older generation is refused.
    generation: Int,
    /// Raised when the leaf leaves the stored lineage. Compared after
    /// `generation`.
    lineage: Int,
    status: Status,
    /// `None` when there is no brief or its entry is off the lineage.
    covers: Option(Covers),
    /// Records after `covers` at the time of the write.
    newer_records: Int,
    /// When the records were counted, in Unix milliseconds.
    records_at: Int,
    /// The model that wrote the brief, 1 to 128 bytes, or `None`.
    model: Option(String),
    /// When the copy was written, in Unix milliseconds.
    written_at: Int,
    /// One entry for each card the view can draw, at most `cards_limit` bytes.
    cards: String,
    /// The projection of section 6, at most `view_limit` bytes.
    view: String,
  )
}

/// Which limit a refused copy went over.
pub type Oversize {
  /// `view` was longer than `view_limit`; the value is its byte length.
  ViewOver(bytes: Int)

  /// `cards` was longer than `cards_limit`; the value is its byte length.
  CardsOver(bytes: Int)
}

/// What `write_copy` did, one value for each way it can end. The caller
/// matches every case, so no result can be dropped by accident.
pub type CopyOutcome {
  /// The copy replaced the row, or created it. `revision` is the stored
  /// revision, the last part of the `view` token.
  Written(revision: Int)

  /// The copy was over a limit. Nothing partial was stored. The row now has
  /// status `too_large`, an empty view and no cards, at the revision given,
  /// and the caller has nothing more to write.
  CopyTooLarge(revision: Int, over: Oversize)

  /// The stored row has a newer `(generation, lineage)`, so nothing changed.
  /// A late write after a deletion or a rewind ends here.
  Stale

  /// No registration has this session id.
  NoSuchSession

  /// The session has moved to another orchestrator. Its copy was removed when
  /// the move finished, and a write that arrives afterwards is refused, so a
  /// session this catalogue gave away shows no insights here.
  MovedAway

  /// SQLite could not complete the write; the row is as it was.
  StorageError(reason: String)
}

/// Stores a copy, unless the stored row is from a newer point.
///
/// The write is an `INSERT .. ON CONFLICT DO UPDATE .. WHERE` statement: the
/// guard `(generation, lineage) >=` the stored pair is evaluated by SQLite in
/// the same step that writes, so a late, duplicate or out-of-order write at an
/// older point can never replace a newer copy or bring back a deleted one. The
/// revision rises by one on each accepted write. The statement runs in one
/// immediate transaction with a read of the session's custody, because a write
/// that was queued before a move finished must not put a copy back for a
/// session this catalogue gave away; that write answers `MovedAway`.
///
/// A write at the same point as the stored row is accepted, because the
/// machine is the only sender and the registry applies its writes in the order
/// it sent them. Nothing here orders two writes at one point.
///
/// The order a caller follows: write the session's store first, then call
/// this. A copy over `view_limit` or `cards_limit`, or one whose status is
/// `TooLarge`, is stored as the `too_large` state by this call, with no
/// `covers`, no cards and an empty view, in the statement that would
/// otherwise have replaced the row. The caller never writes the state
/// separately, so there is no step between a failed oversize write and the
/// old view staying on screen. `CopyTooLarge` reports it.
///
/// A failure leaves the copy behind and nothing else. The machine rewrites
/// the copy when it next opens the session.
///
/// ## Examples
///
/// ```gleam
/// // insights.write_copy(store, id, copy) == insights.Written(1)
/// ```
pub fn write_copy(
  catalogue: Catalogue,
  session_id: String,
  copy: Copy,
) -> CopyOutcome {
  let #(stored, over) = fit(copy)

  // The transaction answers an outcome, except that a registration that does
  // not exist surfaces as `Missing` and any other failure as an error.
  case
    catalogue.atomic(catalogue, fn() {
      write_if_served(catalogue, session_id, stored, over)
    })
  {
    Ok(outcome) -> outcome
    Error(catalogue.Missing) -> NoSuchSession
    Error(error) -> StorageError(string.inspect(error))
  }
}

/// The write itself, after the custody check, inside the caller's immediate
/// transaction. A session that has moved away takes no copy, and a registration
/// that does not exist answers `Missing`.
fn write_if_served(
  catalogue: Catalogue,
  session_id: String,
  stored: Copy,
  over: Option(Oversize),
) -> Result(CopyOutcome, catalogue.Error) {
  use custody <- result.try(catalogue.custody(catalogue, session_id))

  // A session that is moving still takes writes, since an abort returns it;
  // one that has moved takes none.
  case custody {
    catalogue.Moved(..) -> Ok(MovedAway)
    catalogue.Resident | catalogue.Moving(..) | catalogue.Imported(..) -> {
      use rows <- result.try(upsert(catalogue, session_id, stored))

      // An accepted write answers its revision, and a write the guard refused
      // answers no row.
      case rows, over {
        [row], Some(over) -> Ok(CopyTooLarge(revision: row.revision, over:))
        [row], None -> Ok(Written(revision: row.revision))

        // The guard refused the write: the stored row has a newer point.
        [], _ -> Ok(Stale)
        [_, _, ..], _ ->
          Error(catalogue.Invalid("one upsert returned two rows"))
      }
    }
  }
}

/// The copy that will be stored: the caller's, or the `too_large` stub when it
/// asks for one or is over a limit, with what was over.
fn fit(copy: Copy) -> #(Copy, Option(Oversize)) {
  let view_bytes = byte_size(copy.view)
  let cards_bytes = byte_size(copy.cards)

  // Either size over its limit stores the stub, and the view is named first
  // when both are. Within the limits, a caller that asked for the too-large
  // status stores the same stub with nothing over.
  case view_bytes > view_limit, cards_bytes > cards_limit {
    True, _ -> #(stub(copy), Some(ViewOver(view_bytes)))
    False, True -> #(stub(copy), Some(CardsOver(cards_bytes)))
    False, False ->
      case copy.status {
        TooLarge -> #(stub(copy), None)
        Current
        | Behind
        | Working
        | Off
        | NoRoute
        | Consent
        | Budget
        | Limit
        | Failed
        | NotRead -> #(copy, None)
      }
  }
}

/// A copy with the `too_large` status and nothing a reader could draw.
fn stub(copy: Copy) -> Copy {
  Copy(..copy, status: TooLarge, covers: None, cards: "", view: "")
}

fn byte_size(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

/// Runs the guarded upsert. A written row answers its revision; a refused
/// write answers nothing.
fn upsert(catalogue: Catalogue, session_id: String, copy: Copy) {
  let #(entry, seq, at, brief) = covers_columns(copy.covers)

  catalogue.query(
    catalogue,
    sql.set_insight_copy(
      session_id:,
      generation: copy.generation,
      lineage: copy.lineage,
      status: status_text(copy.status),
      covers_entry: entry,
      covers_seq: seq,
      covers_at: at,
      brief_no: brief,
      newer_records: copy.newer_records,
      records_at: copy.records_at,
      model: copy.model,
      written_at: copy.written_at,
      cards: copy.cards,
      view: copy.view,
    ),
  )
}

/// The four nullable columns of a `Covers`, all present or all absent, which
/// is what the table's own check requires.
fn covers_columns(
  covers: Option(Covers),
) -> #(Option(String), Option(Int), Option(Int), Option(Int)) {
  case covers {
    Some(Covers(entry:, seq:, at:, brief:)) -> #(
      Some(entry),
      Some(seq),
      Some(at),
      Some(brief),
    )
    None -> #(None, None, None, None)
  }
}

/// What "Delete insights" asks the catalogue to keep for the session: a copy
/// of the new generation that says insights are off.
pub type Stub {
  Stub(
    /// The session's new generation, one more than before the delete.
    generation: Int,
    /// The control cell's lineage, which a delete does not change.
    lineage: Int,
    /// When the stub was written, in Unix milliseconds.
    at: Int,
  )
}

/// What `erase` did.
pub type EraseOutcome {
  /// The stub replaced the copy, and every reader's caught-up mark and line
  /// marks for the session were removed in the same transaction.
  Erased(revision: Int)

  /// The stored copy has a newer point, so the delete was already followed by
  /// more activity; nothing was removed and no mark was touched.
  Superseded

  /// No registration has this session id.
  EraseNoSuchSession

  /// The session has moved to another orchestrator; nothing was written.
  EraseMovedAway

  /// SQLite could not complete the transaction; nothing changed.
  EraseFailed(reason: String)
}

/// The catalogue half of "Delete insights" (section 4).
///
/// After the store commits, the registry calls this once. In one immediate
/// transaction it writes a stub copy (status `off`, no cards, an empty view)
/// of the new generation through the same guard as `write_copy`, and only if
/// that write is accepted it removes every reader's caught-up mark and line
/// marks for the session. A copy at a newer point means the cleanup was
/// already done and the session has moved on, so a repeated call removes
/// nothing that a reader made since. The caller runs it on every
/// `insights.delete`, so a call that was lost to a crash is finished by the
/// retry.
///
/// ## Examples
///
/// ```gleam
/// // insights.erase(store, id, insights.Stub(generation: 4, lineage: 2, at: 9))
/// ```
pub fn erase(
  catalogue: Catalogue,
  session_id: String,
  stub: Stub,
) -> EraseOutcome {
  let off =
    Copy(
      generation: stub.generation,
      lineage: stub.lineage,
      status: Off,
      covers: None,
      newer_records: 0,
      records_at: stub.at,
      model: None,
      written_at: stub.at,
      cards: "",
      view: "",
    )

  // As for `write_copy`: a missing registration surfaces as `Missing`.
  case
    catalogue.atomic(catalogue, fn() {
      erase_in_transaction(catalogue, session_id, off)
    })
  {
    Ok(outcome) -> outcome
    Error(catalogue.Missing) -> EraseNoSuchSession
    Error(error) -> EraseFailed(string.inspect(error))
  }
}

/// The cleanup inside its transaction: the custody check, the stub through the
/// copy's guard, and, only when the stub was accepted, the removal of every
/// reader's marks. A stub the guard refused answers `Superseded` and removes
/// nothing.
fn erase_in_transaction(
  catalogue: Catalogue,
  session_id: String,
  off: Copy,
) -> Result(EraseOutcome, catalogue.Error) {
  use custody <- result.try(catalogue.custody(catalogue, session_id))

  // A session that has moved away has no insights here to erase.
  case custody {
    catalogue.Moved(..) -> Ok(EraseMovedAway)
    catalogue.Resident | catalogue.Moving(..) | catalogue.Imported(..) -> {
      use written <- result.try(upsert(catalogue, session_id, off))

      // An accepted stub answers its revision and the marks go with it.
      case written {
        [row] -> {
          use Nil <- result.try(catalogue.statement(
            catalogue,
            sql.delete_insight_marks(session_id),
          ))
          use Nil <- result.try(catalogue.statement(
            catalogue,
            sql.delete_insight_caught_up(session_id),
          ))
          Ok(Erased(revision: row.revision))
        }
        _ -> Ok(Superseded)
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Who is reading
// ---------------------------------------------------------------------------

/// One reader's right to one session, as `access.authorization` found it.
///
/// There is no way to read, press or mark without one, and none to build one
/// without an `access.Authority`, so the caller has to ask who may see the
/// session before it asks for what is in it. The type does not say the
/// authority was for this session and this principal: it records the pair the
/// caller names, and the caller is responsible for naming the pair it asked
/// about.
pub opaque type Held {
  Held(session_id: String, reader: String)
}

/// Builds a `Held` from the authority the access check returned.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(authority) = access.authorization(store, reader.id, id)
/// // insights.held(reader, authority, id)
/// ```
pub fn held(
  reader: access.Principal,
  authority: access.Authority,
  session_id: String,
) -> Held {
  case authority {
    access.Owner | access.Participant(_) -> Held(session_id:, reader: reader.id)
  }
}

/// The session a `Held` names.
pub fn held_session(held: Held) -> String {
  held.session_id
}

/// The reader a `Held` names.
pub fn held_reader(held: Held) -> String {
  held.reader
}

// ---------------------------------------------------------------------------
// Reads
// ---------------------------------------------------------------------------

/// Why a read did not run or could not finish.
pub type ReadError {
  /// The request named more sessions than the read takes.
  TooManySessions(limit: Int)

  /// SQLite failed, or a stored row broke its own grammar.
  ReadFailed(reason: String)
}

/// The columns of a copy that are neither `cards` nor `view`.
pub type Row {
  Row(
    generation: Int,
    lineage: Int,
    revision: Int,
    status: Status,
    covers: Option(Covers),
    newer_records: Int,
    records_at: Int,
    model: Option(String),
    written_at: Int,
  )
}

/// A reader's caught-up mark on one session.
pub type CaughtUp {
  CaughtUp(
    /// The copy's `(generation, lineage)` when the mark was stored.
    generation: Int,
    lineage: Int,
    /// The newest store sequence the reader has seen.
    seq: Int,
    /// The newest brief number the reader has seen.
    brief: Int,
    /// The time of the record at `seq`, in Unix milliseconds.
    at: Int,
    /// When the reader pressed, in Unix milliseconds.
    pressed_at: Int,
  )
}

/// One session's copy without its view, for the ordering read.
pub type Head {
  Head(
    session_id: String,
    row: Row,
    /// The `cards` column as stored, up to `cards_limit` bytes.
    cards: String,
    /// This reader's caught-up mark, whatever its point.
    caught_up: Option(CaughtUp),
  )
}

/// One session's copy with its raw view.
pub type ViewRead {
  ViewRead(
    session_id: String,
    row: Row,
    /// The stored `view` text, up to `view_limit` bytes, undecoded.
    view: String,
    caught_up: Option(CaughtUp),
  )
}

/// The few columns a press checks, read without the view or the cards.
pub type PressState {
  PressState(
    generation: Int,
    lineage: Int,
    revision: Int,
    covers_seq: Option(Int),
    brief_no: Option(Int),
  )
}

/// Reads the copy columns, and this reader's caught-up mark, for up to
/// `batch_limit` sessions, in the order given. A session with no copy is left
/// out, which the caller reads as `not_read`.
///
/// The read is a keyed lookup of each session in one snapshot, so the rows and
/// marks it returns belong to one catalogue state. It never reads a `view`.
///
/// The caller has already filtered the request by authority, and a `Held` is
/// what proves it.
///
/// ## Examples
///
/// ```gleam
/// // insights.heads(store, [held_a, held_b]) == Ok([head_a])
/// ```
pub fn heads(
  catalogue: Catalogue,
  sessions: List(Held),
) -> Result(List(Head), ReadError) {
  use Nil <- result.try(within_batch_limit(sessions))

  catalogue.coherent(catalogue, fn() {
    list.try_fold(sessions, [], fn(found, held) {
      use head <- result.try(read_head(catalogue, held))

      // A session with no copy is left out, which the caller reads as unread.
      case head {
        Some(head) -> Ok([head, ..found])
        None -> Ok(found)
      }
    })
  })
  |> result.map(list.reverse)
  |> result.map_error(read_failed)
}

/// Refuses a request that names more sessions than a batch takes, before any
/// row is read.
fn within_batch_limit(sessions: List(Held)) -> Result(Nil, ReadError) {
  case list.drop(sessions, batch_limit) {
    [] -> Ok(Nil)
    [_, ..] -> Error(TooManySessions(batch_limit))
  }
}

/// One session's columns and this reader's mark, or nothing when the session
/// has no copy.
fn read_head(
  catalogue: Catalogue,
  held: Held,
) -> Result(Option(Head), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_columns(held.session_id),
  ))

  // The primary key allows at most one row, so a second is a damaged file.
  case rows {
    [] -> Ok(None)
    [row] -> {
      use shaped <- result.try(shape(
        generation: row.generation,
        lineage: row.lineage,
        revision: row.revision,
        status: row.status,
        entry: row.covers_entry,
        seq: row.covers_seq,
        at: row.covers_at,
        brief: row.brief_no,
        newer_records: row.newer_records,
        records_at: row.records_at,
        model: row.model,
        written_at: row.written_at,
      ))
      use caught_up <- result.try(read_caught_up(catalogue, held))
      Ok(Some(Head(held.session_id, shaped, row.cards, caught_up)))
    }
    [_, _, ..] -> Error(catalogue.Invalid("duplicate insight copy"))
  }
}

/// Reads one session's copy with its raw view and this reader's caught-up
/// mark. `None` means no copy has been written.
///
/// The view is up to `view_limit` bytes, and the caller decodes it. The
/// daemon's reads of up to eight sessions call this once for each and finish
/// one row before reading the next, so only one view is in memory at a time.
/// A page of one session's cards is built from a fresh call and checks the
/// `revision` against the token it was given.
///
/// ## Examples
///
/// ```gleam
/// // insights.read_view(store, held) == Ok(Some(view_read))
/// ```
pub fn read_view(
  catalogue: Catalogue,
  held: Held,
) -> Result(Option(ViewRead), ReadError) {
  catalogue.coherent(catalogue, fn() {
    use rows <- result.try(catalogue.query(
      catalogue,
      sql.insight_copy_view(held.session_id),
    ))

    // The primary key allows at most one row, so a second is a damaged file.
    case rows {
      [] -> Ok(None)
      [row] -> {
        use shaped <- result.try(shape(
          generation: row.generation,
          lineage: row.lineage,
          revision: row.revision,
          status: row.status,
          entry: row.covers_entry,
          seq: row.covers_seq,
          at: row.covers_at,
          brief: row.brief_no,
          newer_records: row.newer_records,
          records_at: row.records_at,
          model: row.model,
          written_at: row.written_at,
        ))
        use caught_up <- result.try(read_caught_up(catalogue, held))
        Ok(Some(ViewRead(held.session_id, shaped, row.view, caught_up)))
      }
      [_, _, ..] -> Error(catalogue.Invalid("duplicate insight copy"))
    }
  })
  |> result.map_error(read_failed)
}

/// Reads the point and brief of one session's copy: the narrow read a press
/// or a mark checks, with no view and no cards. `None` means no copy.
///
/// ## Examples
///
/// ```gleam
/// // insights.read_press_state(store, held) == Ok(Some(state))
/// ```
pub fn read_press_state(
  catalogue: Catalogue,
  held: Held,
) -> Result(Option(PressState), ReadError) {
  press_state(catalogue, held.session_id)
  |> result.map_error(read_failed)
}

/// The narrow copy read, shared by `read_press_state`, a press and a mark, so
/// that each judges the same columns.
fn press_state(
  catalogue: Catalogue,
  session_id: String,
) -> Result(Option(PressState), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_press(session_id),
  ))

  // The primary key allows at most one row, so a second is a damaged file.
  case rows {
    [] -> Ok(None)
    [row] ->
      Ok(
        Some(PressState(
          generation: row.generation,
          lineage: row.lineage,
          revision: row.revision,
          covers_seq: row.covers_seq,
          brief_no: row.brief_no,
        )),
      )
    [_, _, ..] -> Error(catalogue.Invalid("duplicate insight copy"))
  }
}

fn read_caught_up(
  catalogue: Catalogue,
  held: Held,
) -> Result(Option(CaughtUp), catalogue.Error) {
  caught_up_of(catalogue, held.session_id, held.reader)
}

/// A reader's caught-up row for a session by its two-part key. The reader is
/// always part of the key, so no other reader's mark can be returned.
fn caught_up_of(
  catalogue: Catalogue,
  session_id: String,
  reader: String,
) -> Result(Option(CaughtUp), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_caught_up_for(session_id, reader),
  ))

  // The primary key allows at most one row, so a second is a damaged file.
  case rows {
    [] -> Ok(None)
    [row] ->
      Ok(
        Some(CaughtUp(
          generation: row.generation,
          lineage: row.lineage,
          seq: row.seq,
          brief: row.brief,
          at: row.at,
          pressed_at: row.pressed_at,
        )),
      )
    [_, _, ..] -> Error(catalogue.Invalid("duplicate caught-up mark"))
  }
}

/// Builds a `Row` from stored columns. A status that is not one of the eleven
/// words, or a covers group that is only partly present, fails the read: the
/// table's checks forbid both, so seeing one means the file was edited, and
/// reading it as some other value would show a reader a state nobody wrote.
fn shape(
  generation generation: Int,
  lineage lineage: Int,
  revision revision: Int,
  status status: String,
  entry entry: Option(String),
  seq seq: Option(Int),
  at at: Option(Int),
  brief brief: Option(Int),
  newer_records newer_records: Int,
  records_at records_at: Int,
  model model: Option(String),
  written_at written_at: Int,
) -> Result(Row, catalogue.Error) {
  use status <- result.try(
    status_from_text(status)
    |> result.replace_error(catalogue.Invalid("unknown insight status")),
  )

  // The four covers columns are all present or all absent.
  use covers <- result.try(case entry, seq, at, brief {
    Some(entry), Some(seq), Some(at), Some(brief) ->
      Ok(Some(Covers(entry:, seq:, at:, brief:)))
    None, None, None, None -> Ok(None)
    _, _, _, _ -> Error(catalogue.Invalid("partial insight covers"))
  })

  Ok(Row(
    generation:,
    lineage:,
    revision:,
    status:,
    covers:,
    newer_records:,
    records_at:,
    model:,
    written_at:,
  ))
}

/// The word the table stores for a status.
pub fn status_text(status: Status) -> String {
  case status {
    Current -> "current"
    Behind -> "behind"
    Working -> "working"
    Off -> "off"
    NoRoute -> "no_route"
    Consent -> "consent"
    Budget -> "budget"
    Limit -> "limit"
    Failed -> "failed"
    TooLarge -> "too_large"
    NotRead -> "not_read"
  }
}

/// The status a stored word names, or an error for any other word.
///
/// ## Examples
///
/// ```gleam
/// assert insights.status_from_text("no_route") == Ok(insights.NoRoute)
/// assert insights.status_from_text("done") == Error(Nil)
/// ```
pub fn status_from_text(text: String) -> Result(Status, Nil) {
  case text {
    "current" -> Ok(Current)
    "behind" -> Ok(Behind)
    "working" -> Ok(Working)
    "off" -> Ok(Off)
    "no_route" -> Ok(NoRoute)
    "consent" -> Ok(Consent)
    "budget" -> Ok(Budget)
    "limit" -> Ok(Limit)
    "failed" -> Ok(Failed)
    "too_large" -> Ok(TooLarge)
    "not_read" -> Ok(NotRead)
    _ -> Error(Nil)
  }
}

fn read_failed(error: catalogue.Error) -> ReadError {
  ReadFailed(string.inspect(error))
}

// ---------------------------------------------------------------------------
// Presses
// ---------------------------------------------------------------------------

/// One reader's request to mark a session caught up.
pub type Press {
  Press(
    held: Held,
    /// The `(generation, lineage)` of the view the cards on screen came from.
    generation: Int,
    lineage: Int,
    /// The `mark_to` of that reply: a store sequence and a brief number.
    seq: Int,
    brief: Int,
    /// The time of the record at `seq`, from the same reply. It is stored with
    /// the sequence it came with, so when the copy covers less than `seq` the
    /// stored sequence is lower and this time is the request's, not the
    /// record's.
    at: Int,
    /// When the press happened, in Unix milliseconds.
    pressed_at: Int,
  )
}

/// Whether a stored mark is lower than the request, because the copy now
/// covers less than the view the reader drew did.
pub type Capping {
  /// The request was stored as sent, or as raised to the old mark.
  AsRequested

  /// The sequence or the brief was lowered to what the copy covers.
  Lowered
}

/// Why a press stored nothing.
pub type PressSkip {
  /// The view's `(generation, lineage)` is not the copy's now.
  StaleView

  /// The copy has no brief, so there is nothing to be caught up to.
  NoBrief

  /// The stored mark already covers the request.
  NoChange

  /// No copy has been written for the session.
  Unknown

  /// The reader is not a principal of this catalogue.
  NoSuchReader
}

/// What one press in a batch did.
pub type PressResult {
  /// The mark now stored.
  Stored(seq: Int, brief: Int, at: Int, capping: Capping)

  /// Nothing was stored, for a reason the reader's app can show.
  Skipped(reason: PressSkip)

  /// SQLite could not complete this press. The others are not affected.
  PressFailed(reason: String)
}

/// Why a batch of presses did not run.
pub type PressRefused {
  /// The batch named more than `batch_limit` sessions.
  TooManyPresses(limit: Int)
}

/// Applies a batch of presses, each in its own immediate transaction, and
/// answers each one in the order given. One failure never fails the rest.
///
/// For one press the transaction reads the copy and the reader's stored mark,
/// then writes. A press at another generation or lineage is `StaleView`; a
/// copy with no brief is `NoBrief`; an unknown session is `Unknown`. The
/// stored sequence is `max(old, min(request, covers))` and the stored brief
/// `max(old, min(request, brief_no))`, where `old` counts only when it is at
/// the same `(generation, lineage)`, and the guarded upsert refuses any value
/// that would lower either. Reading the copy and writing the mark share one
/// transaction, so a copy write cannot land between the cap and the store.
/// Two presses that arrive together are applied one after the other and the
/// outcome is the same in either order.
///
/// ## Examples
///
/// ```gleam
/// // insights.press(store, [press]) == Ok([Stored(7312, 12, 90, AsRequested)])
/// ```
pub fn press(
  catalogue: Catalogue,
  presses: List(Press),
) -> Result(List(PressResult), PressRefused) {
  case list.drop(presses, batch_limit) {
    [_, ..] -> Error(TooManyPresses(batch_limit))
    [] -> Ok(list.map(presses, press_one(catalogue, _)))
  }
}

/// One press in its own immediate transaction, so a failure of this press
/// leaves the others alone.
fn press_one(catalogue: Catalogue, press: Press) -> PressResult {
  // A transaction that failed on a constraint may have a reader that is not a
  // principal, which `press_failure` checks.
  case
    catalogue.atomic(catalogue, fn() { press_in_transaction(catalogue, press) })
  {
    Ok(result) -> result
    Error(catalogue.Database(reason)) -> press_failure(catalogue, press, reason)
    Error(other) -> PressFailed(string.inspect(other))
  }
}

/// A press fails on the foreign key when its reader is not a principal, which
/// the failure path confirms by asking for the principal.
fn press_failure(
  catalogue: Catalogue,
  press: Press,
  reason: String,
) -> PressResult {
  case access.get(catalogue, press.held.reader) {
    Error(catalogue.Missing) -> Skipped(NoSuchReader)
    Ok(_) | Error(_) -> PressFailed(reason)
  }
}

/// The decision of one press: the copy decides whether it is stale or has no
/// brief, and only a current copy with a brief reaches `store_press`.
fn press_in_transaction(
  catalogue: Catalogue,
  press: Press,
) -> Result(PressResult, catalogue.Error) {
  use state <- result.try(press_state(catalogue, press.held.session_id))

  // No copy, another point and no brief each store nothing, in that order.
  case state {
    None -> Ok(Skipped(Unknown))
    Some(state)
      if state.generation != press.generation || state.lineage != press.lineage
    -> Ok(Skipped(StaleView))
    Some(PressState(covers_seq: Some(covers), brief_no: Some(brief_now), ..)) ->
      store_press(catalogue, press, covers, brief_now)
    Some(_) -> Ok(Skipped(NoBrief))
  }
}

/// Caps the request at the copy, keeps whatever the reader already had at
/// this point, and lets the guarded upsert decide whether anything changed.
fn store_press(
  catalogue: Catalogue,
  press: Press,
  covers_seq: Int,
  brief_now: Int,
) -> Result(PressResult, catalogue.Error) {
  let session_id = press.held.session_id
  use old <- result.try(caught_up_of(catalogue, session_id, press.held.reader))

  let capped_seq = int.min(press.seq, covers_seq)
  let capped_brief = int.min(press.brief, brief_now)
  let #(seq, brief, at) = raise(old, press, capped_seq, capped_brief)

  use Nil <- result.try(catalogue.statement(
    catalogue,
    sql.set_insight_caught_up(
      session_id:,
      principal_id: press.held.reader,
      generation: press.generation,
      lineage: press.lineage,
      seq:,
      brief:,
      at:,
      pressed_at: press.pressed_at,
    ),
  ))
  use changed <- result.try(rows_changed(catalogue))

  // The guard in SQL refused the write when no row changed, which means the
  // stored mark already covers the request. Otherwise the answer says whether
  // the copy's cap lowered either number.
  case changed, capped_seq < press.seq || capped_brief < press.brief {
    0, _ -> Ok(Skipped(NoChange))
    _, True -> Ok(Stored(seq:, brief:, at:, capping: Lowered))
    _, False -> Ok(Stored(seq:, brief:, at:, capping: AsRequested))
  }
}

/// The values to store: the capped request, raised to the reader's old mark
/// where that mark is at the same `(generation, lineage)`, so neither number
/// goes down. `at` follows the sequence: it is the old mark's when that
/// sequence was kept, and the request's otherwise.
fn raise(
  old: Option(CaughtUp),
  press: Press,
  seq: Int,
  brief: Int,
) -> #(Int, Int, Int) {
  // Only an old mark at the same point counts, and it keeps its time when its
  // sequence was kept.
  case old {
    Some(old)
      if old.generation == press.generation && old.lineage == press.lineage
    -> {
      // The old time stays with the old sequence when that sequence is kept.
      let at = case old.seq >= seq {
        True -> old.at
        False -> press.at
      }

      #(int.max(old.seq, seq), int.max(old.brief, brief), at)
    }
    Some(_) | None -> #(seq, brief, press.at)
  }
}

/// How many rows the last statement on this connection changed. It is read
/// inside the press's transaction, so no other statement can come between.
fn rows_changed(catalogue: Catalogue) -> Result(Int, catalogue.Error) {
  use rows <- result.try(catalogue.query(catalogue, sql.insight_changes()))

  // `changes()` always answers one row.
  case rows {
    [row] -> Ok(row.changes)
    [] | [_, _, ..] ->
      Error(catalogue.Invalid("changes() did not answer one row"))
  }
}

// ---------------------------------------------------------------------------
// Line marks
// ---------------------------------------------------------------------------

/// A reader's verdict on one card.
pub type Mark {
  Useful
  Noise
  Wrong
}

/// What a reader asks for on one card.
pub type MarkChange {
  /// Sets the mark, or replaces the reader's earlier mark on the card.
  Put(card_id: String, mark: Mark)

  /// Removes the reader's mark. The card need not exist in any view, so a
  /// mark whose card is gone can always be cleared.
  Clear(card_id: String)
}

/// Why a mark was not stored or cleared.
pub type MarkRefusal {
  /// The view's `(generation, lineage)` is not the copy's now.
  MarkStaleView

  /// No copy has been written for the session.
  NoCopy

  /// The card id is not 1 to 64 bytes.
  BadCardId

  /// The reader is not a principal of this catalogue.
  UnknownReader
}

/// What `mark` did.
pub type MarkResult {
  /// The mark is stored. `evicted` names the card whose mark was removed
  /// because the reader was at `marks_limit` and this card had none.
  Marked(evicted: Option(String))

  /// The reader's mark on the card is gone, or was never there.
  Cleared

  /// Nothing changed, for the reason given.
  Refused(reason: MarkRefusal)

  /// SQLite could not complete the change; nothing changed.
  MarkFailed(reason: String)
}

/// Sets, replaces or clears one reader's mark on one card.
///
/// `view` is the `(generation, lineage)` of the reply the card came from; it
/// must be the copy's now, for a clear as well as a set, and the caller
/// checks that a card it sets is in that view, because this module never
/// parses one. A mark stores the view's generation. A reader who is at
/// `marks_limit` marks and sets a card that has none loses their oldest mark
/// (by `marked_at`, then card id) in the same transaction, so the count never
/// passes the limit.
///
/// ## Examples
///
/// ```gleam
/// // insights.mark(store, held, 3, 5, insights.Put("b1.r2", insights.Useful), at)
/// ```
pub fn mark(
  catalogue: Catalogue,
  held: Held,
  generation generation: Int,
  lineage lineage: Int,
  change change: MarkChange,
  marked_at marked_at: Int,
) -> MarkResult {
  case valid_card(change) {
    False -> Refused(BadCardId)
    True ->
      case
        catalogue.atomic(catalogue, fn() {
          mark_in_transaction(
            catalogue,
            held,
            generation,
            lineage,
            change,
            marked_at,
          )
        })
      {
        Ok(result) -> result
        Error(catalogue.Database(reason)) ->
          mark_failure(catalogue, held, reason)
        Error(other) -> MarkFailed(string.inspect(other))
      }
  }
}

/// Whether the card id fits the column's own bound of 1 to 64 bytes.
fn valid_card(change: MarkChange) -> Bool {
  let size = byte_size(change.card_id)
  size >= 1 && size <= 64
}

/// A mark fails on the foreign key when its reader is not a principal, which
/// the failure path confirms by asking for the principal.
fn mark_failure(
  catalogue: Catalogue,
  held: Held,
  reason: String,
) -> MarkResult {
  case access.get(catalogue, held.reader) {
    Error(catalogue.Missing) -> Refused(UnknownReader)
    Ok(_) | Error(_) -> MarkFailed(reason)
  }
}

/// The decision of one mark: the copy must exist and be at the view's point,
/// and then a clear removes the row and a put writes it.
fn mark_in_transaction(
  catalogue: Catalogue,
  held: Held,
  generation: Int,
  lineage: Int,
  change: MarkChange,
  marked_at: Int,
) -> Result(MarkResult, catalogue.Error) {
  use state <- result.try(press_state(catalogue, held.session_id))

  // No copy and another point refuse both changes, in that order. A clear
  // needs nothing else, and a put goes on to make room.
  case state, change {
    None, _ -> Ok(Refused(NoCopy))
    Some(state), _
      if state.generation != generation || state.lineage != lineage
    -> Ok(Refused(MarkStaleView))
    Some(_), Clear(card_id:) -> {
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_mark(held.session_id, held.reader, card_id),
      ))
      Ok(Cleared)
    }
    Some(_), Put(card_id:, mark:) ->
      put_mark(catalogue, held, generation, card_id, mark, marked_at)
  }
}

/// Writes a mark, first removing the reader's oldest when this card is new to
/// them and they hold `marks_limit` already.
fn put_mark(
  catalogue: Catalogue,
  held: Held,
  generation: Int,
  card_id: String,
  mark: Mark,
  marked_at: Int,
) -> Result(MarkResult, catalogue.Error) {
  use evicted <- result.try(make_room(catalogue, held, card_id))
  use Nil <- result.try(catalogue.statement(
    catalogue,
    sql.set_insight_mark(
      held.session_id,
      held.reader,
      card_id,
      generation,
      mark_text(mark),
      marked_at,
    ),
  ))
  Ok(Marked(evicted:))
}

/// Removes the reader's oldest mark when a card that has none is about to
/// take the reader past `marks_limit`, and answers the card removed, if any.
fn make_room(
  catalogue: Catalogue,
  held: Held,
  card_id: String,
) -> Result(Option(String), catalogue.Error) {
  use existing <- result.try(catalogue.query(
    catalogue,
    sql.insight_mark_of(held.session_id, held.reader, card_id),
  ))
  use counted <- result.try(catalogue.query(
    catalogue,
    sql.insight_mark_count(held.session_id, held.reader),
  ))

  // Only a new card can pass the limit; replacing a card's own mark cannot.
  case existing, counted {
    [], [count] if count.count >= marks_limit -> evict_oldest(catalogue, held)
    _, _ -> Ok(None)
  }
}

/// Removes the reader's oldest mark by `marked_at`, then card id.
fn evict_oldest(
  catalogue: Catalogue,
  held: Held,
) -> Result(Option(String), catalogue.Error) {
  use oldest <- result.try(catalogue.query(
    catalogue,
    sql.insight_oldest_mark(held.session_id, held.reader),
  ))

  // A reader at the limit always has an oldest mark.
  case oldest {
    [row] -> {
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_mark(held.session_id, held.reader, row.card_id),
      ))
      Ok(Some(row.card_id))
    }
    _ -> Ok(None)
  }
}

/// The word the table stores for a mark.
fn mark_text(mark: Mark) -> String {
  case mark {
    Useful -> "useful"
    Noise -> "noise"
    Wrong -> "wrong"
  }
}

/// One stored line mark.
pub type LineMark {
  LineMark(
    card_id: String,
    /// The generation of the view the mark was made on.
    generation: Int,
    mark: Mark,
    marked_at: Int,
  )
}

/// Reads this reader's marks on one session, by card id, at most
/// `marks_limit`. Marks of an older generation are returned as stored; the
/// caller applies only the ones at the copy's generation.
///
/// ## Examples
///
/// ```gleam
/// // insights.marks(store, held) == Ok([insights.LineMark("b1.r2", 3, insights.Useful, 9)])
/// ```
pub fn marks(
  catalogue: Catalogue,
  held: Held,
) -> Result(List(LineMark), ReadError) {
  catalogue.query(
    catalogue,
    sql.insight_marks_for(held.session_id, held.reader),
  )
  |> result.try(fn(rows) { list.try_map(rows, line_mark) })
  |> result.map_error(read_failed)
}

/// A stored mark row as a typed mark. A word that is not one of the three fails
/// the read and is never read as another mark.
fn line_mark(row: sql.InsightMarksFor) -> Result(LineMark, catalogue.Error) {
  case row.mark {
    "useful" -> Ok(Useful)
    "noise" -> Ok(Noise)
    "wrong" -> Ok(Wrong)
    _ -> Error(catalogue.Invalid("unknown insight mark"))
  }
  |> result.map(fn(mark) {
    LineMark(row.card_id, row.generation, mark, row.marked_at)
  })
}
