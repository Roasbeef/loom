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
////    value the table would refuse is named and refused before any SQL, a copy
////    from an older `(generation, lineage)` is refused, and a copy over a size
////    limit is stored as the too-large state by the same call.
//// 2. `press` records that a reader has seen everything up to the copy's
////    newest brief, capped at what the copy covers and never moving a mark
////    back.
//// 3. `mark` sets, replaces or clears a reader's mark on one card.
//// 4. `erase` is the cleanup after "Delete insights": a stub copy of the new
////    generation, with every reader's marks and caught-up marks removed.
//// 5. `heads` reads the columns of up to 24 copies, `read_view` reads one raw
////    view, and `marks` one reader's marks on one session.
////
//// Deleting a session, moving it away and importing it remove these rows in
//// `storage/catalogue`, in the same transaction as the custody change.
////
//// ## Where access is checked
////
//// Not here. Every read, press and mark takes a `session_id` and a `reader_id`
//// and reads exactly that reader's rows, so one reader's marks cannot be
//// returned for another. Whether the reader may see the session is decided by
//// the caller, as for every other catalogue read (`access.authorization`, and
//// the registry's `session_authority`), and it must be decided before the
//// session is read: a caller filters its request down to the sessions the
//// reader holds and only then calls `heads`, `read_view` or `marks`. A session
//// the reader does not hold must never reach this module.
////
//// ## What the machine knows, and what the registry does with an outcome
////
//// The machine sends each copy to the registry with a fire-and-forget command,
//// so it gets no reply. It sends its copies in the order it made them, and the
//// registry applies them in the order it receives them from that one sender.
//// The machine knows what it sent and when. It cannot know whether a copy was
//// written, was older than the row, was refused or failed, so it does nothing
//// in answer to one: the copy it sends next supersedes the last, and the
//// reconcile at open rewrites the copy whatever was lost. Every outcome below
//// is for the registry, which logs each one except `Written` and
//// `CopyTooLarge`.
////
//// - `Written` and `CopyTooLarge`: stored.
//// - `Stale`, `NoSuchSession`, `MovedAway`: the write was obsolete and was
////   dropped.
//// - `Invalid(field, replacement)`: the copy had a value the table would
////   refuse, which is a bug in the machine. The row can never go on looking
////   current because of it: `write_copy` has already replaced the row with a
////   valid copy of status `Failed` at the same point, in the same atomic step
////   (`replacement` says whether that was stored, was older, or was refused for
////   a session that has moved or does not exist). A bad generation or lineage
////   has no point to write at, so nothing is written (`NoPoint`) and the
////   registry's log is the only trace.
//// - `StorageError`: an I/O failure. The copy lags until the next write or the
////   reconcile at open, which `written_at` and `records_at` make visible. This
////   lag is accepted.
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

/// The largest generation or lineage the table accepts.
const point_ceiling = 2_147_483_647

/// The range of SQLite's integer. A Gleam integer outside it cannot be bound.
const int_ceiling = 9_223_372_036_854_775_807

const int_floor = -9_223_372_036_854_775_808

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

/// A value the table's CHECK constraints would refuse, named so a caller can
/// say which one. `validate` is the one rule for all of them.
pub type Field {
  /// A generation outside 0 to 2,147,483,647.
  Generation

  /// A lineage outside 0 to 2,147,483,647.
  Lineage

  /// A store sequence below 0.
  Seq

  /// A brief number below 1.
  Brief

  /// A count of newer records below 0.
  NewerRecords

  /// A model name that is empty or longer than 128 bytes.
  Model

  /// A card id that is empty or longer than 64 bytes.
  CardId

  /// A view nonce that is not exactly 32 lower-case hex digits.
  Nonce

  /// A time that does not fit SQLite's 64-bit integer. The table has no CHECK
  /// on a time, but a larger integer cannot be bound, so it is judged here.
  Time
}

/// The point a copy's brief covers: the newest record it read, when that
/// record was made, and the brief's number.
pub type Covers {
  Covers(
    /// The entry id of the record.
    entry: String,
    /// The record's store sequence, at least 0.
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
    /// Records after `covers` at the time of the write, at least 0.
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

/// Which limit a copy went over.
pub type Oversize {
  /// `view` was longer than `view_limit`; the value is its byte length.
  ViewOver(bytes: Int)

  /// `cards` was longer than `cards_limit`; the value is its byte length.
  CardsOver(bytes: Int)
}

/// What happened to the `Failed` copy that `write_copy` writes in place of a
/// copy with a bad value. It is for the registry's log: the machine gets no
/// reply, and the copy it sent is already replaced.
pub type Replacement {
  /// The `Failed` copy is stored at this revision.
  Replaced(revision: Int)

  /// The stored row has a newer point, so it was left alone.
  ReplacementStale

  /// No registration has this session id.
  ReplacementNoSuchSession

  /// The session has moved away, so nothing was written.
  ReplacementMovedAway

  /// SQLite could not complete the write; the old row stands.
  ReplacementFailed(reason: String)

  /// The generation or lineage was bad, so there was no point to write at.
  NoPoint
}

/// What `write_copy` did, one value for each way it can end. A caller that
/// matches with a `case` and no catch-all cannot leave one unhandled.
pub type CopyOutcome {
  /// The copy replaced the row, or created it. `revision` is the stored
  /// revision, the last part of the `view` token. A copy whose status is
  /// `TooLarge` and whose sizes are within the limits is stored as the
  /// too-large stub and also answers `Written`.
  Written(revision: Int)

  /// The copy was over a size limit. Nothing partial was stored. The row now
  /// has status `too_large`, an empty view and no cards, at the revision
  /// given, and the caller has nothing more to write.
  CopyTooLarge(revision: Int, over: Oversize)

  /// A value the table would refuse, named. The bad copy is never stored. When
  /// the point is valid the call itself replaces the row with a valid copy of
  /// status `Failed` at the same point, so the old row cannot go on looking
  /// current, and `replacement` says what happened to that copy. A bad
  /// generation or lineage leaves no point to write at, and answers `NoPoint`
  /// with nothing written.
  Invalid(field: Field, replacement: Replacement)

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
/// Every value the table has a CHECK for, and every integer that must fit
/// SQLite's, is validated first (`validate`), so a bad value is named in
/// `Invalid` and never reaches SQL, and nothing is changed or dropped silently:
/// the bad copy is not stored. The row is instead replaced, in the same call,
/// by a valid `Failed` copy at the same point (see `Replacement`), so it cannot
/// go on looking current. The write of a good copy is an `INSERT .. ON
/// CONFLICT DO UPDATE .. WHERE` statement: the guard `(generation, lineage) >=`
/// the stored pair is evaluated by SQLite in the same step that writes, so a
/// late, duplicate or out-of-order write at an older point can never replace a
/// newer copy or bring back a deleted one. The revision rises by one on each
/// accepted write. The statement runs in one immediate transaction with a read
/// of the session's custody, because a write that was queued before a move
/// finished must not put a copy back for a session this catalogue gave away;
/// that write answers `MovedAway`.
///
/// Two writes at the same point are both accepted, and each adds one to the
/// revision. The guard does not order them: one machine sends a session's
/// copies, one at a time, and the registry applies them in the order it
/// received them.
///
/// The order a caller follows: write the session's store first, then call
/// this. A copy over `view_limit` or `cards_limit`, or one whose status is
/// `TooLarge`, is stored as the too-large state by this call, with no
/// `covers`, no cards and an empty view, in the statement that would otherwise
/// have replaced the row. The caller never writes the state separately, so
/// there is no step between a failed oversize write and the old view staying
/// on screen. Only an oversize copy answers `CopyTooLarge`.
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
  // A value the table would refuse never reaches SQL. A bad generation or
  // lineage leaves no point to write at. Any other bad value is replaced by a
  // valid `Failed` copy at the same point, written through the same guard.
  case validate_point(copy.generation, copy.lineage), validate_values(copy) {
    Error(field), _ -> Invalid(field, NoPoint)
    Ok(Nil), Error(field) ->
      Invalid(field, replace_with_failed(catalogue, session_id, copy))
    Ok(Nil), Ok(Nil) -> {
      let #(stored, over) = fit(copy)

      // The transaction answers where the write landed, except that a
      // registration that does not exist surfaces as `Missing`.
      case
        catalogue.atomic(catalogue, fn() { land(catalogue, session_id, stored) })
      {
        Ok(Landed(revision)) -> written(revision, over)
        Ok(Older) -> Stale
        Ok(Away) -> MovedAway
        Error(catalogue.Missing) -> NoSuchSession
        Error(error) -> StorageError(string.inspect(error))
      }
    }
  }
}

/// Writes the valid `Failed` copy that stands in for a copy with a bad value:
/// the same point, no covers, no model, no newer records and empty cards and
/// view. Its times are the copy's own when they fit a 64-bit integer, and 0
/// when they do not, so the replacement is always bindable. It goes through
/// `land`, so an older point cannot replace a newer row, and a session that has
/// moved or does not exist is refused, exactly as for any other copy.
fn replace_with_failed(
  catalogue: Catalogue,
  session_id: String,
  copy: Copy,
) -> Replacement {
  let failed =
    Copy(
      generation: copy.generation,
      lineage: copy.lineage,
      status: Failed,
      covers: None,
      newer_records: 0,
      records_at: time_or_zero(copy.records_at),
      model: None,
      written_at: time_or_zero(copy.written_at),
      cards: "",
      view: "",
    )

  // The same transaction and guard as any copy, mapped to what a log needs.
  case
    catalogue.atomic(catalogue, fn() { land(catalogue, session_id, failed) })
  {
    Ok(Landed(revision)) -> Replaced(revision)
    Ok(Older) -> ReplacementStale
    Ok(Away) -> ReplacementMovedAway
    Error(catalogue.Missing) -> ReplacementNoSuchSession
    Error(error) -> ReplacementFailed(string.inspect(error))
  }
}

fn time_or_zero(time: Int) -> Int {
  case validate(Time, time) {
    Ok(Nil) -> time
    Error(_) -> 0
  }
}

/// The outcome of a write that landed: oversize when a limit was passed.
fn written(revision: Int, over: Option(Oversize)) -> CopyOutcome {
  // Only an oversize copy is reported as too large.
  case over {
    Some(over) -> CopyTooLarge(revision:, over:)
    None -> Written(revision:)
  }
}

/// Where a guarded copy write went.
type Landing {
  /// The session has moved away, so nothing was written.
  Away

  /// The guard refused the write: the stored row has a newer point.
  Older

  /// The row was written at this revision.
  Landed(revision: Int)
}

/// The custody check and the guarded upsert, which `write_copy` and `erase`
/// share, inside the caller's immediate transaction. A registration that does
/// not exist answers `Missing`.
fn land(
  catalogue: Catalogue,
  session_id: String,
  copy: Copy,
) -> Result(Landing, catalogue.Error) {
  use custody <- result.try(catalogue.custody(catalogue, session_id))

  // A session that is moving still takes writes, since an abort returns it;
  // one that has moved takes none.
  case custody {
    catalogue.Moved(..) -> Ok(Away)
    catalogue.Resident | catalogue.Moving(..) | catalogue.Imported(..) -> {
      use rows <- result.try(upsert(catalogue, session_id, copy))

      // An accepted write answers its revision, and a write the guard refused
      // answers no row.
      case rows {
        [row] -> Ok(Landed(revision: row.revision))
        [] -> Ok(Older)
        [_, _, ..] -> Error(catalogue.Invalid("one upsert returned two rows"))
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

// ---------------------------------------------------------------------------
// The one rule for values the table refuses
// ---------------------------------------------------------------------------

/// Checks one value against the table's own rule and names the field if it
/// would be refused. Every caller that writes a value with a CHECK goes
/// through here, so the rules cannot drift from the schema or from each other.
///
/// ## Examples
///
/// ```gleam
/// assert insights.validate(insights.Model, 129) == Error(insights.Model)
/// assert insights.validate(insights.Model, 128) == Ok(Nil)
/// ```
pub fn validate(field: Field, value: Int) -> Result(Nil, Field) {
  // The value is the number to judge: a generation, a lineage, a sequence, a
  // brief number, a count, or a byte length for the two text fields.
  let fits = value >= int_floor && value <= int_ceiling

  // Each field has the table's own bound, and every integer must also fit
  // SQLite's, since a larger one cannot be bound.
  let holds = case field {
    Generation | Lineage -> value >= 0 && value <= point_ceiling
    Seq | NewerRecords -> value >= 0 && fits
    Brief -> value >= 1 && fits
    Model -> value >= 1 && value <= 128
    CardId -> value >= 1 && value <= 64

    // A nonce is judged by its text in `validate_nonce`; as a number it is its
    // length, which must be 32.
    Nonce -> value == 32
    Time -> fits
  }

  // The same field comes back, so the caller can say which one was refused.
  case holds {
    True -> Ok(Nil)
    False -> Error(field)
  }
}

/// Every value of a copy except its point that has a CHECK or must fit a 64-bit
/// integer, in the order of the columns. The point is judged first and apart,
/// because a copy with a bad value but a good point is replaced by a `Failed`
/// copy at that point.
fn validate_values(copy: Copy) -> Result(Nil, Field) {
  use Nil <- result.try(validate(NewerRecords, copy.newer_records))
  use Nil <- result.try(validate(Time, copy.records_at))
  use Nil <- result.try(validate(Time, copy.written_at))

  // A brief's sequence, number and time are judged only when the copy has one.
  use Nil <- result.try(case copy.covers {
    Some(covers) -> {
      use Nil <- result.try(validate(Seq, covers.seq))
      use Nil <- result.try(validate(Time, covers.at))
      validate(Brief, covers.brief)
    }
    None -> Ok(Nil)
  })

  // A model name is judged by its byte length, as the column is.
  case copy.model {
    Some(model) -> validate(Model, byte_size(model))
    None -> Ok(Nil)
  }
}

/// Checks a view nonce: exactly 32 lower-case hex digits, the form the column's
/// default makes. A view token that carries anything else is refused, so a
/// malformed nonce can never be compared with a stored one and match.
///
/// ## Examples
///
/// ```gleam
/// assert insights.validate_nonce(string.repeat("a", 32)) == Ok(Nil)
/// assert insights.validate_nonce("A") == Error(insights.Nonce)
/// ```
pub fn validate_nonce(nonce: String) -> Result(Nil, Field) {
  let digits = string.to_graphemes(nonce)
  let is_digit = fn(digit) { string.contains("0123456789abcdef", digit) }

  // The length is checked first, so a long text is not walked.
  case byte_size(nonce) == 32 && list.all(digits, is_digit) {
    True -> Ok(Nil)
    False -> Error(Nonce)
  }
}

fn validate_point(generation: Int, lineage: Int) -> Result(Nil, Field) {
  use Nil <- result.try(validate(Generation, generation))
  validate(Lineage, lineage)
}

// ---------------------------------------------------------------------------
// "Delete insights"
// ---------------------------------------------------------------------------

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

  /// The stub's generation or lineage is outside what the table accepts.
  EraseInvalid(field: Field)

  /// No registration has this session id.
  EraseNoSuchSession

  /// The session has moved to another orchestrator; nothing was written.
  EraseMovedAway

  /// SQLite could not complete the transaction; nothing changed.
  EraseFailed(reason: String)
}

/// The catalogue half of "Delete insights" (section 4).
///
/// After the store commits, the registry calls this once, and it replies to
/// `insights.delete` only afterwards, so a later switch-on is handled after
/// the cleanup. In one immediate transaction it writes a stub copy (status
/// `off`, no cards, an empty view) of the new generation through the same
/// guard and custody check as `write_copy`, and only if that write is accepted
/// it removes every reader's caught-up mark and line marks for the session. A
/// copy at a newer point means the cleanup was already done and the session
/// has moved on, so a repeated call removes nothing that a reader made since.
/// The caller runs it on every `insights.delete`, so a call that was lost to a
/// crash is finished by the retry.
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
  // A generation or lineage the table would refuse is named before any SQL.
  case
    result.try(validate_point(stub.generation, stub.lineage), fn(_) {
      validate(Time, stub.at)
    })
  {
    Error(field) -> EraseInvalid(field)
    Ok(Nil) -> {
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
  }
}

/// The cleanup inside its transaction: the stub through the copy's guard and
/// custody check, and, only when the stub was accepted, the removal of every
/// reader's marks.
fn erase_in_transaction(
  catalogue: Catalogue,
  session_id: String,
  off: Copy,
) -> Result(EraseOutcome, catalogue.Error) {
  use landing <- result.try(land(catalogue, session_id, off))

  // A stub the guard refused removes nothing, and a session that has moved
  // away has no insights here to erase.
  case landing {
    Away -> Ok(EraseMovedAway)
    Older -> Ok(Superseded)
    Landed(revision:) -> {
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_marks(session_id),
      ))
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_caught_up(session_id),
      ))
      Ok(Erased(revision:))
    }
  }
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
    /// 32 hex digits made when the row was inserted and never changed by an
    /// update. A row that is removed (a deleted session, or one moved away and
    /// back) and written again gets a new one, so `generation.lineage.revision`
    /// together with it names one copy only, where the three numbers alone can
    /// repeat after a removal. A page of a read is valid only if the nonce it
    /// was built from still equals the stored one.
    nonce: String,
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
    /// The time of the record at `seq`, in Unix milliseconds: the copy's own
    /// time for it when `seq` was the copy's `covers.seq`, the old mark's time
    /// when its sequence was kept, and otherwise the time the reply the reader
    /// drew gave for that sequence, but no later than the copy's `covers.at`
    /// at the time. Never a clock, and never later than the newest record the
    /// copy covered.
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

/// Reads the copy columns, and this reader's caught-up mark, for up to
/// `batch_limit` sessions, in the order given. A session with no copy is left
/// out, which the caller reads as `not_read`.
///
/// The read is a keyed lookup of each session in one snapshot, so the rows and
/// marks it returns belong to one catalogue state. It never reads a `view`.
/// The caller has already filtered `session_ids` to the sessions the reader
/// holds (see the module header).
///
/// ## Examples
///
/// ```gleam
/// // insights.heads(store, [a, b], reader_id: "alice") == Ok([head_a])
/// ```
pub fn heads(
  catalogue: Catalogue,
  session_ids: List(String),
  reader_id reader_id: String,
) -> Result(List(Head), ReadError) {
  // A batch is bounded before any row is read.
  case list.drop(session_ids, batch_limit) {
    [_, ..] -> Error(TooManySessions(batch_limit))
    [] ->
      catalogue.coherent(catalogue, fn() {
        list.try_fold(session_ids, [], fn(found, session_id) {
          use head <- result.try(read_head(catalogue, session_id, reader_id))

          // A session with no copy is left out, which the caller reads as
          // unread.
          case head {
            Some(head) -> Ok([head, ..found])
            None -> Ok(found)
          }
        })
      })
      |> result.map(list.reverse)
      |> result.map_error(read_failed)
  }
}

/// One session's columns, cards and this reader's mark, or nothing when the
/// session has no copy.
fn read_head(
  catalogue: Catalogue,
  session_id: String,
  reader_id: String,
) -> Result(Option(Head), catalogue.Error) {
  use found <- result.try(read_row(catalogue, session_id))

  // No row means no copy, and the other columns are not read.
  case found {
    None -> Ok(None)
    Some(row) -> {
      use cards <- result.try(read_cards(catalogue, session_id))
      use caught_up <- result.try(caught_up_of(catalogue, session_id, reader_id))
      Ok(Some(Head(session_id:, row:, cards:, caught_up:)))
    }
  }
}

/// Reads one session's copy with its raw view and this reader's caught-up
/// mark. `None` means no copy has been written.
///
/// The view is up to `view_limit` bytes, and the caller decodes it. The
/// daemon's reads of up to eight sessions call this once for each and finish
/// one row before reading the next, so only one view is in memory at a time. A
/// page of one session's cards is built from a fresh call and checks the
/// `revision` against the token it was given. The caller has already decided
/// that the reader may see the session (see the module header).
///
/// ## Examples
///
/// ```gleam
/// // insights.read_view(store, id, reader_id: "alice") == Ok(Some(view_read))
/// ```
pub fn read_view(
  catalogue: Catalogue,
  session_id: String,
  reader_id reader_id: String,
) -> Result(Option(ViewRead), ReadError) {
  catalogue.coherent(catalogue, fn() {
    use found <- result.try(read_row(catalogue, session_id))

    // No row means no copy, and the view is not read.
    case found {
      None -> Ok(None)
      Some(row) -> {
        use view <- result.try(read_view_text(catalogue, session_id))
        use caught_up <- result.try(caught_up_of(
          catalogue,
          session_id,
          reader_id,
        ))
        Ok(Some(ViewRead(session_id:, row:, view:, caught_up:)))
      }
    }
  })
  |> result.map_error(read_failed)
}

/// The columns of a copy that are neither `cards` nor `view`, shared by every
/// read of a copy so that each decodes them the same way.
fn read_row(
  catalogue: Catalogue,
  session_id: String,
) -> Result(Option(Row), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_columns(session_id),
  ))

  // The primary key allows at most one row, so a second is a damaged file.
  case rows {
    [] -> Ok(None)
    [row] -> result.map(shape(row), Some)
    [_, _, ..] -> Error(catalogue.Invalid("duplicate insight copy"))
  }
}

/// The `cards` column of one copy.
fn read_cards(
  catalogue: Catalogue,
  session_id: String,
) -> Result(String, catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_cards(session_id),
  ))

  // The row was read a moment ago in the same snapshot, so it is there.
  case rows {
    [row] -> Ok(row.cards)
    [] | [_, _, ..] -> Error(catalogue.Invalid("insight cards are not one row"))
  }
}

/// The `view` column of one copy.
fn read_view_text(
  catalogue: Catalogue,
  session_id: String,
) -> Result(String, catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_view(session_id),
  ))

  // The row was read a moment ago in the same snapshot, so it is there.
  case rows {
    [row] -> Ok(row.view)
    [] | [_, _, ..] -> Error(catalogue.Invalid("insight view is not one row"))
  }
}

/// Builds a `Row` from the stored columns. A status that is not one of the
/// eleven words, or a covers group that is only partly present, fails the
/// read: the table's checks forbid both, so seeing one means the file was
/// edited, and reading it as some other value would show a reader a state
/// nobody wrote.
fn shape(row: sql.InsightCopyColumns) -> Result(Row, catalogue.Error) {
  use status <- result.try(
    status_from_text(row.status)
    |> result.replace_error(catalogue.Invalid("unknown insight status")),
  )

  // The four covers columns are all present or all absent.
  use covers <- result.try(
    case row.covers_entry, row.covers_seq, row.covers_at, row.brief_no {
      Some(entry), Some(seq), Some(at), Some(brief) ->
        Ok(Some(Covers(entry:, seq:, at:, brief:)))
      None, None, None, None -> Ok(None)
      _, _, _, _ -> Error(catalogue.Invalid("partial insight covers"))
    },
  )

  Ok(Row(
    generation: row.generation,
    lineage: row.lineage,
    revision: row.revision,
    nonce: row.nonce,
    status:,
    covers:,
    newer_records: row.newer_records,
    records_at: row.records_at,
    model: row.model,
    written_at: row.written_at,
  ))
}

/// A reader's caught-up row for a session by its two-part key. The reader is
/// always part of the key, so no other reader's mark can be returned.
fn caught_up_of(
  catalogue: Catalogue,
  session_id: String,
  reader_id: String,
) -> Result(Option(CaughtUp), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_caught_up_for(session_id, reader_id),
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
    session_id: String,
    reader_id: String,
    /// The `(generation, lineage)` of the view the cards on screen came from.
    generation: Int,
    lineage: Int,
    /// The nonce of the same view token. A press applies only to the row the
    /// reader's view came from: a row that was removed and written again, or
    /// a session id that came back from another file, has another nonce, and
    /// the press is `StaleView` though its generation and lineage repeat. The
    /// revision is not compared, because an older view of the same row is still
    /// the row the cards came from.
    nonce: String,
    /// The `mark_to` of that reply: a store sequence and a brief number.
    seq: Int,
    brief: Int,
    /// The time of the record at `seq`, which the same reply gave
    /// (`mark_to.at`, equal to its `covers_to.at`). It is a record's time and
    /// never a clock reading. It is used only when the stored sequence is
    /// neither the copy's `covers.seq` nor the reader's old sequence, and then
    /// the lesser of it and the copy's `covers.at` is stored, so it can never
    /// label a mark later than the newest covered record.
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

  /// A value of the press that the table would refuse.
  BadPressValue(field: Field)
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
/// stored sequence is `max(old, min(request, covers_seq))` and the stored brief
/// `max(old, min(request, brief_no))`, where `old` counts only when it is at
/// the same `(generation, lineage)`, and the guarded upsert refuses any value
/// that would lower either. Reading the copy and writing the mark share one
/// transaction, so a copy write cannot land between the cap and the store.
/// Two presses that arrive together are applied one after the other and the
/// outcome is the same in either order.
///
/// The stored time follows the stored sequence. When the sequence is the
/// copy's `covers.seq`, the copy's own `covers.at` is stored, whatever the
/// press or an older mark said, because the copy is the one place that knows
/// the time of the record it covers. That rule comes first, so it also wins
/// when the reader's old sequence is the same record. Otherwise, when the
/// stored sequence is the old mark's, the old time is kept. Otherwise it is
/// the press's `at`, the time the reply gave for that sequence, but never later
/// than the copy's `covers.at`: the lesser of the two is stored.
///
/// The caller has already decided that the reader may see each session (see
/// the module header).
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
  // A batch is bounded before any press runs.
  case list.drop(presses, batch_limit) {
    [_, ..] -> Error(TooManyPresses(batch_limit))
    [] -> Ok(list.map(presses, press_one(catalogue, _)))
  }
}

/// One press in its own immediate transaction, so a failure of this press
/// leaves the others alone.
fn press_one(catalogue: Catalogue, press: Press) -> PressResult {
  // A value the table would refuse is named before any SQL.
  case validate_press(press) {
    Error(field) -> Skipped(BadPressValue(field))
    Ok(Nil) ->
      case
        catalogue.atomic(catalogue, fn() {
          press_in_transaction(catalogue, press)
        })
      {
        Ok(result) -> result
        Error(error) -> PressFailed(string.inspect(error))
      }
  }
}

/// The values of a press that have a CHECK or must fit SQLite's integer: the
/// view's point, the sequence, the brief number and both times.
fn validate_press(press: Press) -> Result(Nil, Field) {
  use Nil <- result.try(validate_point(press.generation, press.lineage))
  use Nil <- result.try(validate_nonce(press.nonce))
  use Nil <- result.try(validate(Seq, press.seq))
  use Nil <- result.try(validate(Time, press.at))
  use Nil <- result.try(validate(Time, press.pressed_at))
  validate(Brief, press.brief)
}

/// What a press and a mark read of the copy: its point and what it covers.
type CopyPoint {
  CopyPoint(
    generation: Int,
    lineage: Int,
    nonce: String,
    covers: Option(PointCovers),
  )
}

/// Whether the stored copy is the one a reader's view came from: the same
/// generation, lineage and nonce. It is the one check a press and a mark share.
/// The revision is not part of it, since an older view of the same row is still
/// that row.
fn is_view_of(
  state: CopyPoint,
  generation: Int,
  lineage: Int,
  nonce: String,
) -> Bool {
  state.generation == generation
  && state.lineage == lineage
  && state.nonce == nonce
}

/// The coverage a press caps at: the sequence, its time and the brief number.
type PointCovers {
  PointCovers(seq: Int, at: Int, brief: Int)
}

/// The narrow copy read shared by a press and a mark, so that both judge the
/// same columns. `None` means no copy.
fn copy_point(
  catalogue: Catalogue,
  session_id: String,
) -> Result(Option(CopyPoint), catalogue.Error) {
  use rows <- result.try(catalogue.query(
    catalogue,
    sql.insight_copy_press(session_id),
  ))

  // The primary key allows at most one row, so a second is a damaged file.
  case rows {
    [] -> Ok(None)
    [row] -> {
      // The three covers columns are all present or all absent.
      use covers <- result.try(
        case row.covers_seq, row.covers_at, row.brief_no {
          Some(seq), Some(at), Some(brief) ->
            Ok(Some(PointCovers(seq:, at:, brief:)))
          None, None, None -> Ok(None)
          _, _, _ -> Error(catalogue.Invalid("partial insight covers"))
        },
      )

      Ok(Some(CopyPoint(row.generation, row.lineage, row.nonce, covers)))
    }
    [_, _, ..] -> Error(catalogue.Invalid("duplicate insight copy"))
  }
}

/// The decision of one press: the copy decides whether it is stale or has no
/// brief, and only a current copy with a brief reaches `store_press`.
fn press_in_transaction(
  catalogue: Catalogue,
  press: Press,
) -> Result(PressResult, catalogue.Error) {
  use state <- result.try(copy_point(catalogue, press.session_id))

  // No copy, another view of the session and no brief each store nothing, in
  // that order. Another view is another point or another row.
  case state {
    None -> Ok(Skipped(Unknown))
    Some(state) ->
      case
        is_view_of(state, press.generation, press.lineage, press.nonce),
        state.covers
      {
        False, _ -> Ok(Skipped(StaleView))
        True, Some(covers) -> store_press(catalogue, press, covers)
        True, None -> Ok(Skipped(NoBrief))
      }
  }
}

/// Caps the request at the copy, keeps whatever the reader already had at
/// this point, and lets the guarded upsert decide whether anything changed.
fn store_press(
  catalogue: Catalogue,
  press: Press,
  covers: PointCovers,
) -> Result(PressResult, catalogue.Error) {
  use old <- result.try(caught_up_of(
    catalogue,
    press.session_id,
    press.reader_id,
  ))

  let capped_seq = int.min(press.seq, covers.seq)
  let capped_brief = int.min(press.brief, covers.brief)
  let #(seq, brief) = raise(old, press, capped_seq, capped_brief)
  let at = stored_at(old, press, covers, seq)

  use stored <- result.try(catalogue.query(
    catalogue,
    sql.set_insight_caught_up(
      session_id: press.session_id,
      principal_id: press.reader_id,
      generation: press.generation,
      lineage: press.lineage,
      seq:,
      brief:,
      at:,
      pressed_at: press.pressed_at,
    ),
  ))

  // The guard in SQL refused the write when no row came back, which means the
  // stored mark already covers the request. Otherwise the answer says whether
  // the copy's cap lowered either number.
  case stored, capped_seq < press.seq || capped_brief < press.brief {
    [], _ -> Ok(Skipped(NoChange))
    [_], True -> Ok(Stored(seq:, brief:, at:, capping: Lowered))
    [_], False -> Ok(Stored(seq:, brief:, at:, capping: AsRequested))
    [_, _, ..], _ -> Error(catalogue.Invalid("one upsert returned two rows"))
  }
}

/// The values to store: the capped request, raised to the reader's old mark
/// where that mark is at the same `(generation, lineage)`, so neither number
/// goes down.
fn raise(
  old: Option(CaughtUp),
  press: Press,
  seq: Int,
  brief: Int,
) -> #(Int, Int) {
  // Only an old mark at the same point counts.
  case old {
    Some(old)
      if old.generation == press.generation && old.lineage == press.lineage
    -> #(int.max(old.seq, seq), int.max(old.brief, brief))
    Some(_) | None -> #(seq, brief)
  }
}

/// The time stored beside the stored sequence. The copy's own time is used
/// when the sequence is the one it covers, because the copy is the one place
/// that knows that record's time; the old time is kept when the old sequence
/// was kept; and only otherwise is the time the reply gave for that sequence
/// used, and then no later than the newest covered record's, so a forged later
/// time cannot make a mark claim a record newer than the copy has. The stored
/// time is therefore never later than `covers.at`, whatever the press sent.
fn stored_at(
  old: Option(CaughtUp),
  press: Press,
  covers: PointCovers,
  seq: Int,
) -> Int {
  // The covered point is judged first, so when the row changes it also wins
  // over an old mark that sits at the same record. A press that changes
  // nothing writes no row, so an old time that differs stays until a press
  // does change the row.
  case seq == covers.seq, old {
    True, _ -> covers.at
    False, Some(old)
      if old.generation == press.generation
      && old.lineage == press.lineage
      && old.seq == seq
    -> old.at
    False, Some(_) | False, None -> int.min(press.at, covers.at)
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

  /// A value of the request that the table would refuse: the card id, or the
  /// view's generation or lineage.
  BadMarkValue(field: Field)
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
/// `generation`, `lineage` and `nonce` are the view token of the reply the card
/// came from (the revision is not needed). They must be the copy's now, for a
/// clear as well as a set, else `MarkStaleView`: a card id of an old copy could
/// otherwise land on a different card of a row that was removed and written
/// again at the same point, since card ids are built from times and repeat
/// across copies. The nonce must be 32 lower-case hex digits or the call is
/// refused naming `Nonce`. The caller
/// checks that a card it sets is in that view, because this module never parses
/// one. A mark stores the view's generation. A reader who is at `marks_limit`
/// marks and sets a card that has none loses their oldest mark (by
/// `marked_at`, then card id) in the same transaction, so the count never
/// passes the limit. The caller has already decided that the reader may see the
/// session (see the module header).
///
/// ## Examples
///
/// ```gleam
/// // insights.mark(store, id, "alice", 3, 5, insights.Put("b1.r2", insights.Useful), at)
/// ```
pub fn mark(
  catalogue: Catalogue,
  session_id session_id: String,
  reader_id reader_id: String,
  generation generation: Int,
  lineage lineage: Int,
  nonce nonce: String,
  change change: MarkChange,
  marked_at marked_at: Int,
) -> MarkResult {
  // A value the table would refuse is named before any SQL.
  case validate_mark(generation, lineage, nonce, change, marked_at) {
    Error(field) -> Refused(BadMarkValue(field))
    Ok(Nil) ->
      case
        catalogue.atomic(catalogue, fn() {
          mark_in_transaction(
            catalogue,
            session_id,
            reader_id,
            generation,
            lineage,
            nonce,
            change,
            marked_at,
          )
        })
      {
        Ok(result) -> result
        Error(error) -> MarkFailed(string.inspect(error))
      }
  }
}

/// The values of a mark request that have a CHECK: the view's point and the
/// card id's byte length.
fn validate_mark(
  generation: Int,
  lineage: Int,
  nonce: String,
  change: MarkChange,
  marked_at: Int,
) -> Result(Nil, Field) {
  use Nil <- result.try(validate_point(generation, lineage))
  use Nil <- result.try(validate_nonce(nonce))
  use Nil <- result.try(validate(Time, marked_at))
  validate(CardId, byte_size(change.card_id))
}

/// The decision of one mark: the copy must exist and be at the view's point,
/// and then a clear removes the row and a put writes it.
fn mark_in_transaction(
  catalogue: Catalogue,
  session_id: String,
  reader_id: String,
  generation: Int,
  lineage: Int,
  nonce: String,
  change: MarkChange,
  marked_at: Int,
) -> Result(MarkResult, catalogue.Error) {
  use state <- result.try(copy_point(catalogue, session_id))

  // The view is current when the stored copy is the row it came from: the same
  // point and the same nonce. With no copy there is nothing to be current.
  let current = case state {
    Some(state) -> is_view_of(state, generation, lineage, nonce)
    None -> False
  }

  // No copy and another view of the session (another point, or another row
  // whose nonce differs) refuse both changes, in that order. A clear needs
  // nothing else, and a put goes on to make room.
  case state, current, change {
    None, _, _ -> Ok(Refused(NoCopy))
    Some(_), False, _ -> Ok(Refused(MarkStaleView))
    Some(_), True, Clear(card_id:) -> {
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_mark(session_id, reader_id, card_id),
      ))
      Ok(Cleared)
    }
    Some(_), True, Put(card_id:, mark:) -> {
      use evicted <- result.try(make_room(
        catalogue,
        session_id,
        reader_id,
        card_id,
      ))
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.set_insight_mark(
          session_id,
          reader_id,
          card_id,
          generation,
          mark_text(mark),
          marked_at,
        ),
      ))
      Ok(Marked(evicted:))
    }
  }
}

/// Removes the reader's oldest mark when a card that has none is about to take
/// the reader past `marks_limit`, and answers the card removed, if any.
fn make_room(
  catalogue: Catalogue,
  session_id: String,
  reader_id: String,
  card_id: String,
) -> Result(Option(String), catalogue.Error) {
  use existing <- result.try(catalogue.query(
    catalogue,
    sql.insight_mark_of(session_id, reader_id, card_id),
  ))
  use counted <- result.try(catalogue.query(
    catalogue,
    sql.insight_mark_count(session_id, reader_id),
  ))

  // Only a new card can pass the limit; replacing a card's own mark cannot.
  case existing, counted {
    [], [count] if count.count >= marks_limit ->
      evict_oldest(catalogue, session_id, reader_id)
    _, _ -> Ok(None)
  }
}

/// Removes the reader's oldest mark by `marked_at`, then card id.
fn evict_oldest(
  catalogue: Catalogue,
  session_id: String,
  reader_id: String,
) -> Result(Option(String), catalogue.Error) {
  use oldest <- result.try(catalogue.query(
    catalogue,
    sql.insight_oldest_mark(session_id, reader_id),
  ))

  // A reader at the limit always has an oldest mark.
  case oldest {
    [row] -> {
      use Nil <- result.try(catalogue.statement(
        catalogue,
        sql.delete_insight_mark(session_id, reader_id, row.card_id),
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
/// caller applies only the ones at the copy's generation. The caller has
/// already decided that the reader may see the session.
///
/// ## Examples
///
/// ```gleam
/// // insights.marks(store, id, reader_id: "alice") == Ok([insights.LineMark("b1.r2", 3, insights.Useful, 9)])
/// ```
pub fn marks(
  catalogue: Catalogue,
  session_id: String,
  reader_id reader_id: String,
) -> Result(List(LineMark), ReadError) {
  catalogue.query(
    catalogue,
    sql.insight_marks_for(session_id, reader_id, marks_limit),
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
