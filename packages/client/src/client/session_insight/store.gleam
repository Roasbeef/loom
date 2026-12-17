//// The session store's insight cells: reading them in bounded pages, and the
//// commits that change them (protocol-change/135, sections 1 and 2).
////
//// ## Flow
////
//// `control` / `cells` → `switched_on` / `switched_off` / `moved` / `part` /
//// `gap` / `briefed` → `commit`
////
//// 1. `control` reads the one control cell, which is all a machine reads just
////    before it sends.
//// 2. `cells` reads every insight cell, facts and claims a key page at a time,
////    each capture well under the snapshot's byte cut.
//// 3. The commit functions are pure. Each turns what was read and what is new
////    into the edits of one transaction, every cell expecting the sequence it
////    was read at, and a new cell expecting to be absent.
//// 4. `commit` applies the edits through the writer. A cell that moved since
////    it was read loses the whole transaction as `Moved` and nothing is stored.
////
//// # Commits
////
//// **E** and **C** are `switched_on`, `switched_off` and `moved`. **P** is
//// `part`: the new facts and claims and the part's end in one transaction, so
//// a crash stores a whole part or none of it, and a part is never stored
//// twice, because a repeat finds the state moved. **F** is `gap`, a part that
//// was not summarized. **B** is `briefed`. There is no reservation commit: the
//// spending budget was removed (the addendum of 2026-12-03), and the `spend`
//// cell is created at zero and never changed.
////
//// **P does not expect the control cell**, so a switch pressed while a request
//// is out does not waste a paid answer; it expects the state, which a deletion
//// changes.
////
//// A cell that does not decode, or whose key disagrees with its number, fails
//// the whole read. A caller that cannot read sends nothing.

import client/session_insight/control.{type Control, type Switch}
import core/json.{type JsonValue}
import core/register
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import runtime/api
import session/session.{type Session}
import session_view/insight/brief.{type Brief}
import session_view/insight/codec
import session_view/insight/fact.{type Claim, type Fact}
import session_view/insight/progress.{type Progress}
import storage/snapshot

/// How long one capture waits, in milliseconds.
const wait_ms = 5000

/// The most fact cells one capture asks for. Forty at 20,480 bytes stay under
/// the snapshot's 1,048,576-byte cut.
const fact_page = 40

/// The most claim cells one capture asks for. Sixty at 14,336 bytes stay under
/// the same cut.
const claim_page = 60

/// The most pages one prefix is read in. It is above the fact and claim
/// limits, so only a store holding more cells than the limits allow reaches it.
const page_limit = 40

/// A value and the sequence of the write that put it there.
pub type At(value) {
  At(value: value, seq: Int)
}

/// Every insight cell of a session.
pub type Cells {
  Cells(
    /// The control cell, absent for a session never switched on.
    control: Option(At(Control)),
    /// The coverage state.
    progress: Option(At(Progress)),
    /// The sequence of the spend cell, which is kept and never changed.
    spend: Option(Int),
    /// The current brief.
    brief: Option(At(Brief)),
    /// Every stored fact, in number order.
    facts: List(Fact),
    /// Every stored claim, in number order.
    claims: List(Claim),
  )
}

/// Why a read or a commit failed.
pub type Fault {
  /// The store did not answer a read.
  Unavailable

  /// A cell does not decode, or its key disagrees with its number. The value
  /// names the key and holds no cell content.
  Damaged(key: String)

  /// A cell moved after it was read, so nothing was written.
  Moved

  /// A value cannot be written within its cell's size.
  Unwritable(key: String)

  /// The commit failed for another reason. The words are the writer's.
  CommitFailed(reason: String)
}

/// The seam the commits go through: `api.edit_reserved_facts` in production.
pub type Writer =
  fn(List(api.ReservedFactEdit)) -> Result(Nil, api.ApiError)

// --- reads -------------------------------------------------------------------

/// The control cell alone.
///
/// ## Examples
///
/// ```gleam
/// // store.control(session) == Ok(None) for a session never switched on.
/// ```
pub fn control(session: Session) -> Result(Option(At(Control)), Fault) {
  use found <- result.try(capture(session, [exact(control.key)]))
  one(found, control.key, fn(value) {
    control.decode(value) |> result.replace_error(Nil)
  })
}

/// Every insight cell. The control, state, spend and brief are read in one
/// capture, and the facts and claims after it a page at a time. A commit that
/// lands between two pages is caught by the sequences the commit expects.
///
/// ## Examples
///
/// ```gleam
/// // store.cells(session)
/// ```
pub fn cells(session: Session) -> Result(Cells, Fault) {
  use singles <- result.try(
    capture(session, [
      exact(control.key),
      exact(state_key),
      exact(spend_key),
      exact(brief_key),
    ]),
  )
  use control <- result.try(
    one(singles, control.key, fn(value) {
      control.decode(value) |> result.replace_error(Nil)
    }),
  )
  use progress <- result.try(one(singles, state_key, decode_state))
  use brief <- result.try(one(singles, brief_key, decode_brief))
  use facts <- result.try(
    paged(session, fact_prefix, fact_page, fn(cell) {
      use found <- result.try(
        codec.fact_of_json(cell.register.value.payload)
        |> result.replace_error(Nil),
      )
      keyed(cell.key, codec.fact_key(found.n), found)
    }),
  )
  use claims <- result.map(
    paged(session, claim_prefix, claim_page, fn(cell) {
      use found <- result.try(
        codec.claim_of_json(cell.register.value.payload)
        |> result.replace_error(Nil),
      )
      keyed(cell.key, codec.claim_key(found.n), found)
    }),
  )

  Cells(
    control:,
    progress:,
    spend: seq_of(singles, spend_key),
    brief:,
    facts:,
    claims:,
  )
}

/// What a store holds under the control cell's key.
pub type Held {
  /// No control cell: insights were never switched on here, or a file's
  /// arrival removed a control cell it could not read (`arrival.disarm`) and
  /// left the cells that were stored under it.
  NoControl

  /// A control cell that reads.
  Readable(At(Control))

  /// A control cell that does not read, at this sequence. Nothing can be
  /// rewritten from it, so a deletion removes it.
  Unreadable(seq: Int)
}

/// The cells "Delete insights" removes or rewrites, read by key and sequence
/// and not decoded, so that a damaged fact or claim can still be deleted.
pub type Erasure {
  Erasure(
    /// The control cell, which is rewritten when it reads and removed when it
    /// does not.
    control: Held,
    /// The sequence of the state cell, when the store holds one.
    state: Option(Int),
    /// The sequence of the brief cell, when the store holds one.
    brief: Option(Int),
    /// The key and sequence of every fact and claim cell.
    cells: List(#(String, Int)),
  )
}

/// Reads what a deletion needs: the control cell, and the key and sequence of
/// every other cell it removes. The spend cell is not read, since a deletion
/// keeps it.
///
/// ## Examples
///
/// ```gleam
/// // store.erasure(session) == Ok(Erasure(None, None, None, []))
/// ```
pub fn erasure(session: Session) -> Result(Erasure, Fault) {
  use singles <- result.try(
    capture(session, [exact(control.key), exact(state_key), exact(brief_key)]),
  )
  use facts <- result.try(
    paged(session, fact_prefix, fact_page, fn(cell) {
      Ok(#(cell.key, cell.register.seq))
    }),
  )
  use claims <- result.map(
    paged(session, claim_prefix, claim_page, fn(cell) {
      Ok(#(cell.key, cell.register.seq))
    }),
  )

  Erasure(
    control: held_control(singles),
    state: seq_of(singles, state_key),
    brief: seq_of(singles, brief_key),
    cells: list.append(facts, claims),
  )
}

/// The control cell of a capture, without failing on one that does not read.
fn held_control(cells: List(snapshot.Cell)) -> Held {
  case list.find(cells, fn(cell) { cell.key == control.key }) {
    Error(Nil) -> NoControl
    Ok(cell) ->
      case control.decode(cell.register.value.payload) {
        Ok(found) -> Readable(At(found, cell.register.seq))
        Error(_) -> Unreadable(cell.register.seq)
      }
  }
}

const state_key = "insight/state"

const spend_key = "insight/spend"

const brief_key = "insight/brief"

const fact_prefix = "insight/fact/"

const claim_prefix = "insight/claim/"

/// An item whose number matches the key it is stored under.
fn keyed(found: String, wanted: String, item: item) -> Result(item, Nil) {
  case found == wanted {
    True -> Ok(item)
    False -> Error(Nil)
  }
}

/// A state cell's value.
fn decode_state(value: JsonValue) -> Result(Progress, Nil) {
  codec.progress_of_json(value) |> result.replace_error(Nil)
}

/// A brief cell's value.
fn decode_brief(value: JsonValue) -> Result(Brief, Nil) {
  codec.brief_of_json(value) |> result.replace_error(Nil)
}

/// One exact `fact.custom` cell.
fn exact(key: String) -> snapshot.Selection {
  snapshot.ExactKey(register.FactCustom, key)
}

/// One capture of some cells.
fn capture(
  session: Session,
  selections: List(snapshot.Selection),
) -> Result(List(snapshot.Cell), Fault) {
  session.snapshot_reader.capture(snapshot.Plan(selections, [], 0), wait_ms)
  |> result.map(fn(cut) { cut.cells })
  |> result.replace_error(Unavailable)
}

/// One cell of a capture decoded, or nothing when the store holds none.
fn one(
  cells: List(snapshot.Cell),
  key: String,
  decode: fn(JsonValue) -> Result(a, Nil),
) -> Result(Option(At(a)), Fault) {
  case list.find(cells, fn(cell) { cell.key == key }) {
    Error(Nil) -> Ok(None)
    Ok(cell) ->
      decode(cell.register.value.payload)
      |> result.map(fn(value) { Some(At(value, cell.register.seq)) })
      |> result.replace_error(Damaged(key))
  }
}

/// The sequence of one cell, when the store holds it. Its value is not read.
fn seq_of(cells: List(snapshot.Cell), key: String) -> Option(Int) {
  list.find(cells, fn(cell) { cell.key == key })
  |> result.map(fn(cell) { cell.register.seq })
  |> option.from_result
}

/// Every cell under `prefix`, in key order, a page at a time.
fn paged(
  session: Session,
  prefix: String,
  size: Int,
  decode: fn(snapshot.Cell) -> Result(item, Nil),
) -> Result(List(item), Fault) {
  page(session, prefix, size, "", page_limit, decode, [])
}

/// One page and the pages after it. `left` bounds the walk, so a store that
/// somehow holds more cells than the limits allow is damage, not a loop.
fn page(
  session: Session,
  prefix: String,
  size: Int,
  after: String,
  left: Int,
  decode: fn(snapshot.Cell) -> Result(item, Nil),
  found: List(List(item)),
) -> Result(List(item), Fault) {
  use unordered <- result.try(
    capture(session, [
      snapshot.KeyPage(register.FactCustom, prefix, after, size),
    ]),
  )

  // A capture does not promise the order of its cells, and the next page
  // starts after the largest key of this one.
  let cells = list.sort(unordered, fn(a, b) { string.compare(a.key, b.key) })
  use items <- result.try(
    list.try_map(cells, fn(cell) {
      decode(cell) |> result.replace_error(Damaged(cell.key))
    }),
  )
  let found = [items, ..found]

  // A short page is the last one; a full page may be followed by another.
  case list.length(cells) < size, list.last(cells) {
    False, Ok(last) if left > 1 ->
      page(session, prefix, size, last.key, left - 1, decode, found)
    False, Ok(_) -> Error(Damaged(prefix))
    True, _ | False, Error(Nil) -> Ok(list.flatten(list.reverse(found)))
  }
}

// --- commits -----------------------------------------------------------------

/// Turning on (commits **E** and **C**): the control cell with the approval,
/// and an empty state and a zero spend wherever either is missing. The
/// generation and lineage of an existing cell are kept.
///
/// ## Examples
///
/// ```gleam
/// // store.switched_on(cells, control.Approved(recipient, ""), leaf)
/// ```
pub fn switched_on(
  held: Cells,
  switch: Switch,
  leaf: String,
) -> Result(List(api.ReservedFactEdit), Fault) {
  // An existing cell keeps its counters and leaf.
  let cell = case held.control {
    Some(At(found, _)) -> control.Control(..found, switch:)
    None -> control.Control(..control.new(leaf), switch:)
  }

  use first <- result.try(control_edit(cell, held.control))
  use state <- result.try(missing_state(held))
  use spend <- result.map(missing_spend(held))

  list.flatten([[first], state, spend])
}

/// Turning off, from the control cell alone, so a damaged fact cannot keep a
/// session on. A session with no control cell is already off, so nothing is
/// written.
///
/// ## Examples
///
/// ```gleam
/// // store.switched_off(control_cell)
/// ```
pub fn switched_off(
  held: Option(At(Control)),
) -> Result(List(api.ReservedFactEdit), Fault) {
  case held {
    None -> Ok([])
    Some(At(found, _) as at) ->
      control_edit(control.Control(..found, switch: control.Off), Some(at))
      |> result.map(fn(edit) { [edit] })
  }
}

/// The control cell with the leaf it was last compared with, and the lineage
/// counter it now has (section 3).
///
/// ## Examples
///
/// ```gleam
/// // store.moved(at, control.Control(..at.value, leaf: entry))
/// ```
pub fn moved(
  held: At(Control),
  cell: Control,
) -> Result(List(api.ReservedFactEdit), Fault) {
  control_edit(cell, Some(held))
  |> result.map(fn(edit) { [edit] })
}

/// "Delete insights" (commit **D**): every fact, claim, state and brief cell
/// removed, and the control cell rewritten with the switch off and the next
/// generation, each expecting the sequence it was read at. The spend cell is
/// kept, so deleting does not reset anything it counts.
///
/// A control cell that does not read is removed with the rest, since there is
/// nothing to rewrite from, and a store with no control cell but other cells
/// has them removed with no control cell written: a file's arrival removes a
/// control cell it cannot read and leaves the facts under it, and a later
/// switch-on would bring them back. The answer is `None` for a store with no
/// cells at all, and its control cell is `None` when the edits write none.
///
/// ## Examples
///
/// ```gleam
/// // store.erased(erasure) == Ok(Some(#(edits, Some(next_cell))))
/// ```
pub fn erased(
  held: Erasure,
) -> Result(Option(#(List(api.ReservedFactEdit), Option(Control))), Fault) {
  let singles =
    list.filter_map(
      [#(state_key, held.state), #(brief_key, held.brief)],
      fn(pair) {
        option.to_result(pair.1, Nil)
        |> result.map(fn(seq) { #(pair.0, seq) })
      },
    )
  let removals =
    list.map(list.append(held.cells, singles), fn(pair) {
      api.ReservedFactRemove(key: pair.0, expected: pair.1)
    })

  // The control cell decides whether anything is rewritten, removed with the
  // rest, or absent.
  case held.control, removals {
    NoControl, [] -> Ok(None)
    NoControl, _ -> Ok(Some(#(removals, None)))
    Unreadable(seq), _ ->
      Ok(
        Some(#(
          [api.ReservedFactRemove(key: control.key, expected: seq), ..removals],
          None,
        )),
      )
    Readable(At(found, _) as at), _ -> {
      let next =
        control.Control(
          ..found,
          switch: control.Off,
          generation: found.generation + 1,
        )
      use rewrite <- result.map(control_edit(next, Some(at)))

      Some(#([rewrite, ..removals], Some(next)))
    }
  }
}

/// A stored part (commit **P**): each new fact and claim expecting to be
/// absent, and the state, with the part's end added, expecting what was read
/// before the request.
///
/// ## Examples
///
/// ```gleam
/// // store.part(facts, claims, state, state_seq)
/// ```
pub fn part(
  facts: List(Fact),
  claims: List(Claim),
  state: Progress,
  state_seq: Int,
) -> Result(List(api.ReservedFactEdit), Fault) {
  let encoded = codec.encode_part(facts, claims)
  use cells <- result.try(list.try_map(
    list.append(encoded.facts, encoded.claims),
    created,
  ))
  use state <- result.map(state_edit(state, Some(state_seq)))

  list.append(cells, [state])
}

/// A part that was not summarized (commit **F**): the state with its gap.
///
/// ## Examples
///
/// ```gleam
/// // store.gap(state_with_gap, state_seq)
/// ```
pub fn gap(
  state: Progress,
  state_seq: Int,
) -> Result(List(api.ReservedFactEdit), Fault) {
  state_edit(state, Some(state_seq)) |> result.map(fn(edit) { [edit] })
}

/// A written brief (commit **B**): the brief and the state that counts it.
///
/// ## Examples
///
/// ```gleam
/// // store.briefed(brief, brief_seq, state, state_seq)
/// ```
pub fn briefed(
  written: Brief,
  brief_seq: Option(Int),
  state: Progress,
  state_seq: Int,
) -> Result(List(api.ReservedFactEdit), Fault) {
  use cell <- result.try(
    codec.encode_brief(written)
    |> result.replace_error(Unwritable(brief_key)),
  )
  use brief <- result.try(set(cell, brief_seq))
  use state <- result.map(state_edit(state, Some(state_seq)))

  [brief, state]
}

/// Applies edits through the writer in one transaction. No edits commit
/// nothing.
///
/// ## Examples
///
/// ```gleam
/// // store.commit(writer, edits)
/// ```
pub fn commit(
  writer: Writer,
  edits: List(api.ReservedFactEdit),
) -> Result(Nil, Fault) {
  case edits {
    [] -> Ok(Nil)
    [_, ..] ->
      writer(edits)
      |> result.map_error(fn(error) {
        case error {
          api.RaceLost -> Moved
          _ -> CommitFailed(describe(error))
        }
      })
  }
}

/// A commit failure as fixed words. The writer's own text is not carried,
/// since it can name what a cell held.
fn describe(_error: api.ApiError) -> String {
  "the insight cells could not be committed"
}

/// The edit of the control cell, expecting the cell as it was read.
fn control_edit(
  cell: Control,
  held: Option(At(Control)),
) -> Result(api.ReservedFactEdit, Fault) {
  use value <- result.map(
    control.encode(cell) |> result.replace_error(Unwritable(control.key)),
  )
  api.ReservedFactSet(api.ReservedFactChange(
    key: control.key,
    value:,
    expected: option.map(held, fn(at) { at.seq }),
  ))
}

/// The empty state, when the store holds none.
fn missing_state(held: Cells) -> Result(List(api.ReservedFactEdit), Fault) {
  case held.progress {
    Some(_) -> Ok([])
    None ->
      state_edit(progress.start(), None) |> result.map(fn(edit) { [edit] })
  }
}

/// The zero spend, when the store holds none.
fn missing_spend(held: Cells) -> Result(List(api.ReservedFactEdit), Fault) {
  // A spend cell that exists is never touched.
  case held.spend {
    Some(_) -> Ok([])
    None -> {
      use cell <- result.try(
        codec.encode_spend(progress.no_spend)
        |> result.replace_error(Unwritable(spend_key)),
      )
      set(cell, None) |> result.map(fn(edit) { [edit] })
    }
  }
}

/// The edit of the state cell.
fn state_edit(
  state: Progress,
  expected: Option(Int),
) -> Result(api.ReservedFactEdit, Fault) {
  use cell <- result.try(
    codec.encode_state(state) |> result.replace_error(Unwritable(state_key)),
  )
  set(cell, expected)
}

/// A new cell, which must be absent.
fn created(cell: codec.Encoded) -> Result(api.ReservedFactEdit, Fault) {
  set(cell, None)
}

/// A checked cell as an edit.
fn set(
  cell: codec.Encoded,
  expected: Option(Int),
) -> Result(api.ReservedFactEdit, Fault) {
  let key = codec.key(cell)
  use value <- result.map(
    codec.parse(codec.text(cell)) |> result.replace_error(Unwritable(key)),
  )
  api.ReservedFactSet(api.ReservedFactChange(key:, value:, expected:))
}
