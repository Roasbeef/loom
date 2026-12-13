//// The insights tables as one stateful property over a real SQLite file.
////
//// `insights_test` pins each rule with an example. This module states the
//// whole behaviour once, as a pure model, and lets `statem` look for the
//// sequence of copy writes, presses, marks, deletes, moves, imports and
//// reopened catalogues that breaks it. The model is written from the proposal
//// (protocol-change/135, sections 4, 5 and 8) and does not call the code under
//// test: it holds plain dictionaries, and `step` says for each command both
//// the answer the catalogue must give and the state it must leave.
////
//// ## The properties
////
//// Besides agreeing with the model after every step, `audit` reads the files
//// back and checks properties that do not depend on the model's rules. The
//// model does not say what time a caught-up mark is labelled with; three more
//// properties (`time-after-covered`, `time-of-covered`, `time-before-record`,
//// see `check_times`) judge it, and an answer's time must equal the row's
//// (`time-reported`). One press in four carries a forged time. The first five:
////
//// 1. `mark-went-back`: at one `(generation, lineage)` a reader's stored
////    sequence and brief number never fall between two reads.
//// 2. `mark-over-copy`: a mark at the copy's own point never covers more than
////    the copy's newest brief covers. The generator keeps the copy's coverage
////    from falling at one point, as the machine does (assumptions A3 and A4).
//// 3. `mark-outlives`: no caught-up mark or line mark is at a point above its
////    copy, and none exists for a session with no copy.
//// 4. `write-overwrote`: the stored copy's point is the highest any accepted
////    write had, so no write that came first replaced one that came later.
//// 5. `rows-left-behind`: a session that is not registered, and one that was
////    moved away, has no row in any of the three tables.
////
//// ## Flow
////
//// `insights_spec` → `execute` → `step` → `audit`
////
//// 1. `step` is the model: it returns the expected `Answer` and the next
////    `Model` for a command, and is the spec's `next_model`.
//// 2. `perform` runs the command on the real catalogue and reduces its result
////    to an `Answer`.
//// 3. `audit` reads every table for every session and reader and compares
////    them with the model, then runs the five properties.
////
//// The seed and counts are fixed, so the gate is deterministic.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import parrot/dev
import qcheck
import statem
import storage/access
import storage/catalogue.{type Catalogue}
import storage/insights
import support/insight_fixtures as fx

const sequence_count = 60

const sequence_length = 40

/// Fixed seeds, so the gate is the same gate on every machine. Several seeds
/// draw several families of history for the cost of a few seconds.
const sequence_seeds = [4417, 9051, 1303, 7742, 2861]

/// eunit's test representation, built in Gleam: a constructor with fields
/// compiles to a tagged tuple, so `Timeout(seconds, body)` is literally
/// `{timeout, Seconds, Body}`. A zero-arity `*_test_` generator returning it is
/// how a gleeunit suite gets a deadline longer than eunit's default five
/// seconds (broker's `bench_exec_test` is the precedent).
pub type EunitTest {
  /// Run `body`, failing it if it outlives `seconds`.
  Timeout(
    /// The deadline eunit enforces on the body.
    seconds: Int,
    /// The test itself.
    body: fn() -> Nil,
  )
}

/// Where a session is: here, in the middle of a move, given away, or taken in.
pub type Custody {
  Here
  Moving
  Away
  Back
}

/// Which copy a reader's view came from: the row stored now, or a row that is
/// not the stored one although it may share its point and revision.
pub type View {
  Current
  Stale
}

/// A command names its session and reader by index into a pool of three and
/// two, and its numbers by small draws, so a stale point, a lower mark and a
/// repeated press are all common.
pub type Command {
  Register(slot: Int)
  DeleteSession(slot: Int)
  WriteCopy(slot: Int, generation: Int, lineage: Int, seq: Int, brief: Int)
  WriteBare(slot: Int, generation: Int, lineage: Int)
  WriteBigCards(slot: Int, generation: Int, lineage: Int)

  /// A copy with one bad value, named by `field` modulo eight: an empty model,
  /// a model of 129 bytes, negative newer records, a negative sequence, a brief
  /// number of 0, a time too big for SQLite, a bad generation, a bad lineage.
  WriteBad(slot: Int, generation: Int, lineage: Int, field: Int)
  /// A press; `skew` 0 gives the time of the record at `seq`, and 1 forges a
  /// time long after anything the copy covers.
  Press(
    slot: Int,
    reader: Int,
    generation: Int,
    lineage: Int,
    seq: Int,
    brief: Int,
    skew: Int,
    view: View,
  )
  PutMark(
    slot: Int,
    reader: Int,
    generation: Int,
    lineage: Int,
    card: Int,
    kind: Int,
    view: View,
  )
  ClearMark(
    slot: Int,
    reader: Int,
    generation: Int,
    lineage: Int,
    card: Int,
    view: View,
  )
  Erase(slot: Int, generation: Int, lineage: Int)
  BeginMove(slot: Int)
  FinishMove(slot: Int)
  ImportBack(slot: Int)
  AbortMove(slot: Int)

  /// Close the catalogue and open the same file again.
  Reopen
}

/// What the model holds for one stored copy: its point, its revision, its
/// status and what its brief covers (`seq` and brief number), if anything.
pub type Copy {
  Copy(
    generation: Int,
    lineage: Int,
    revision: Int,
    status: insights.Status,
    covers: Option(#(Int, Int)),
  )
}

/// A reader's stored caught-up mark: its point, sequence and brief number.
pub type Mark {
  Mark(generation: Int, lineage: Int, seq: Int, brief: Int)
}

/// The expected catalogue.
pub type Model {
  Model(
    registered: Dict(Int, Custody),
    copies: Dict(Int, Copy),
    caught_up: Dict(#(Int, Int), Mark),
    marks: Dict(#(Int, Int), Dict(Int, #(Int, Int))),
    // The highest coverage a copy has had at its present point, which the
    // generator never lets a later copy at that point fall below.
    peak: Dict(Int, #(Int, Int)),
    // The highest point an accepted write has had since the rows were last
    // removed, which property 4 compares with the stored copy.
    ceiling: Dict(Int, #(Int, Int)),
    // The readers whose caught-up mark was, at some point, written by a press
    // that carried a forged time. A reader not in it never sent one, so the
    // mark's time must be exactly the time of its record (`time-honest`).
    forged: Dict(#(Int, Int), Nil),
    ticks: Int,
  )
}

/// An operation's answer.
pub type Answer {
  Copied(insights.CopyOutcome)
  Pressed(insights.PressResult)
  Marked(insights.MarkResult)
  Erased(insights.EraseOutcome)
  Catalogued(Result(Nil, catalogue.Error))
  Done
}

type Sut {
  Sut(
    store: Catalogue,
    path: String,
    readers: List(access.Principal),
    // What the last audit saw of each reader's mark, for property 1.
    seen: Dict(#(Int, Int), Mark),
  )
}

pub fn fail(tag: String, detail: String) -> Result(a, statem.Violation) {
  Error(statem.Violation(tag:, detail:))
}

fn agree(
  tag: String,
  label: String,
  expected: a,
  observed: a,
) -> Result(Nil, statem.Violation) {
  case expected == observed {
    True -> Ok(Nil)
    False ->
      fail(
        tag,
        label
          <> ": expected "
          <> string.inspect(expected)
          <> " but the catalogue gave "
          <> string.inspect(observed),
      )
  }
}

// --- the model --------------------------------------------------------------

fn empty() -> Model {
  Model(
    registered: dict.new(),
    copies: dict.new(),
    caught_up: dict.new(),
    marks: dict.new(),
    peak: dict.new(),
    ceiling: dict.new(),
    forged: dict.new(),
    ticks: 1,
  )
}

fn wipe(model: Model, slot: Int) -> Model {
  Model(
    ..model,
    copies: dict.delete(model.copies, slot),
    caught_up: drop_slot(model.caught_up, slot),
    marks: drop_slot(model.marks, slot),
    forged: drop_slot(model.forged, slot),
    peak: dict.delete(model.peak, slot),
    ceiling: dict.delete(model.ceiling, slot),
  )
}

fn drop_slot(rows: Dict(#(Int, Int), a), slot: Int) -> Dict(#(Int, Int), a) {
  dict.filter(rows, fn(key, _) { key.0 != slot })
}

/// Whether a write at this point is older than the copy stored, if any.
fn older_than_stored(
  stored: Result(Copy, Nil),
  generation: Int,
  lineage: Int,
) -> Bool {
  case stored {
    Ok(held) ->
      !pair_at_least(#(generation, lineage), #(held.generation, held.lineage))
    Error(Nil) -> False
  }
}

fn pair_at_least(left: #(Int, Int), right: #(Int, Int)) -> Bool {
  left.0 > right.0 || left.0 == right.0 && left.1 >= right.1
}

/// The expected answer and next model of a command.
pub fn step(model: Model, command: Command) -> #(Answer, Model) {
  let ticked = Model(..model, ticks: model.ticks + 1)

  case command {
    Register(slot:) -> #(
      Catalogued(Ok(Nil)),
      Model(..ticked, registered: case dict.has_key(model.registered, slot) {
        True -> model.registered
        False -> dict.insert(model.registered, slot, Here)
      }),
    )

    DeleteSession(slot:) ->
      case dict.get(model.registered, slot) {
        Error(Nil) -> #(Catalogued(Error(catalogue.Missing)), ticked)
        Ok(Away) | Ok(Moving) -> #(
          Catalogued(Error(catalogue.Conflict)),
          ticked,
        )
        Ok(Here) | Ok(Back) -> #(
          Catalogued(Ok(Nil)),
          Model(
            ..wipe(ticked, slot),
            registered: dict.delete(model.registered, slot),
          ),
        )
      }

    WriteCopy(slot:, generation:, lineage:, seq:, brief:) ->
      write(ticked, slot, generation, lineage, Some(#(seq, brief)), Plain)

    WriteBare(slot:, generation:, lineage:) ->
      write(ticked, slot, generation, lineage, None, Plain)

    WriteBigCards(slot:, generation:, lineage:) ->
      write(ticked, slot, generation, lineage, Some(#(1, 1)), BigCards)

    WriteBad(slot:, generation:, lineage:, field:) ->
      write_bad(ticked, slot, generation, lineage, field % 8)

    Press(slot:, reader:, generation:, lineage:, seq:, brief:, skew:, view:) ->
      press(ticked, slot, reader, #(generation, lineage), #(seq, brief), #(
        skew,
        view,
      ))

    PutMark(slot:, reader:, generation:, lineage:, card:, kind:, view:) ->
      put_mark(
        ticked,
        slot,
        reader,
        #(generation, lineage),
        card,
        Some(kind),
        view,
      )

    ClearMark(slot:, reader:, generation:, lineage:, card:, view:) ->
      put_mark(ticked, slot, reader, #(generation, lineage), card, None, view)

    Erase(slot:, generation:, lineage:) ->
      erase(ticked, slot, generation, lineage)

    // Beginning a move changes no row, and the session still takes writes.
    BeginMove(slot:) -> #(
      Catalogued(Ok(Nil)),
      Model(..ticked, registered: dict.insert(model.registered, slot, Moving)),
    )

    // Finishing the move is what removes the rows.
    FinishMove(slot:) -> #(
      Catalogued(Ok(Nil)),
      Model(
        ..wipe(ticked, slot),
        registered: dict.insert(model.registered, slot, Away),
      ),
    )

    ImportBack(slot:) -> #(
      Catalogued(Ok(Nil)),
      Model(
        ..wipe(ticked, slot),
        registered: dict.insert(model.registered, slot, Back),
      ),
    )

    // An abort returns the session as resident and removes nothing.
    AbortMove(slot:) -> #(
      Catalogued(Ok(Nil)),
      Model(..ticked, registered: dict.insert(model.registered, slot, Here)),
    )

    Reopen -> #(Done, ticked)
  }
}

type Size {
  Plain
  BigCards
  FailedCopy
}

/// A copy with a bad value: with a bad generation or lineage there is no point
/// to write at and nothing changes; otherwise the model stores the failed copy
/// that replaces it, at the same point and through the same guards, and says
/// what became of it.
fn write_bad(
  model: Model,
  slot: Int,
  generation: Int,
  lineage: Int,
  field: Int,
) -> #(Answer, Model) {
  let named = case field {
    0 | 1 -> insights.Model
    2 -> insights.NewerRecords
    3 -> insights.Seq
    4 -> insights.Brief
    5 -> insights.Time
    6 -> insights.Generation
    _ -> insights.Lineage
  }

  case field >= 6 {
    True -> #(Copied(insights.Invalid(named, insights.NoPoint)), model)
    False -> {
      let #(answer, next) =
        write(model, slot, generation, lineage, None, FailedCopy)
      let replacement = case answer {
        Copied(insights.Written(revision)) -> insights.Replaced(revision)
        Copied(insights.Stale) -> insights.ReplacementStale
        Copied(insights.NoSuchSession) -> insights.ReplacementNoSuchSession
        Copied(insights.MovedAway) -> insights.ReplacementMovedAway
        _ -> insights.ReplacementFailed("the model has no such answer")
      }
      #(Copied(insights.Invalid(named, replacement)), next)
    }
  }
}

fn write(
  model: Model,
  slot: Int,
  generation: Int,
  lineage: Int,
  covers: Option(#(Int, Int)),
  size: Size,
) -> #(Answer, Model) {
  let point = #(generation, lineage)

  let found = dict.get(model.copies, slot)
  case
    dict.get(model.registered, slot),
    older_than_stored(found, generation, lineage)
  {
    Error(Nil), _ -> #(Copied(insights.NoSuchSession), model)
    Ok(Away), _ -> #(Copied(insights.MovedAway), model)
    Ok(_), True -> #(Copied(insights.Stale), model)
    Ok(_), False -> {
      let revision = case found {
        Ok(held) -> held.revision + 1
        Error(Nil) -> 1
      }
      let #(status, stored, outcome) = case size {
        Plain -> #(insights.Current, covers, insights.Written(revision))
        FailedCopy -> #(insights.Failed, None, insights.Written(revision))
        BigCards -> #(
          insights.TooLarge,
          None,
          insights.CopyTooLarge(
            revision,
            insights.CardsOver(insights.cards_limit + 1),
          ),
        )
      }
      let status = case covers, size {
        None, Plain -> insights.NotRead
        None, FailedCopy -> insights.Failed
        _, _ -> status
      }
      let same_point = case found {
        Ok(held) -> held.generation == generation && held.lineage == lineage
        Error(Nil) -> False
      }
      let peak = case stored, same_point, dict.get(model.peak, slot) {
        Some(now), True, Ok(before) -> #(
          int.max(now.0, before.0),
          int.max(now.1, before.1),
        )
        Some(now), _, _ -> now
        None, True, Ok(before) -> before
        None, _, _ -> #(0, 0)
      }
      let ceiling = case dict.get(model.ceiling, slot) {
        Ok(highest) ->
          case pair_at_least(point, highest) {
            True -> point
            False -> highest
          }
        Error(Nil) -> point
      }
      #(
        Copied(outcome),
        Model(
          ..model,
          copies: dict.insert(
            model.copies,
            slot,
            Copy(generation:, lineage:, revision:, status:, covers: stored),
          ),
          peak: dict.insert(model.peak, slot, peak),
          ceiling: dict.insert(model.ceiling, slot, ceiling),
        ),
      )
    }
  }
}

fn press(
  model: Model,
  slot: Int,
  reader: Int,
  point: #(Int, Int),
  asked: #(Int, Int),
  sent: #(Int, View),
) -> #(Answer, Model) {
  case dict.get(model.copies, slot) {
    Error(Nil) -> #(Pressed(insights.Skipped(insights.Unknown)), model)
    Ok(held)
      if held.generation != point.0 || held.lineage != point.1 || sent.1 == Stale
    -> #(Pressed(insights.Skipped(insights.StaleView)), model)
    Ok(Copy(covers: None, ..)) -> #(
      Pressed(insights.Skipped(insights.NoBrief)),
      model,
    )
    Ok(Copy(covers: Some(covers), ..)) -> {
      let capped = #(int.min(asked.0, covers.0), int.min(asked.1, covers.1))
      let lowered = capped.0 < asked.0 || capped.1 < asked.1
      let old = case dict.get(model.caught_up, #(slot, reader)) {
        Ok(Mark(generation:, lineage:, ..) as mark)
          if #(generation, lineage) == point
        -> Some(mark)
        Ok(_) | Error(Nil) -> None
      }
      let #(seq, brief) = case old {
        Some(mark) -> #(
          int.max(mark.seq, capped.0),
          int.max(mark.brief, capped.1),
        )
        None -> capped
      }
      // The model does not work the stored time out. It answers every time as
      // 0, and `audit` checks the time against properties that hold whatever
      // rule chose it (see `check_times`).
      let at = 0
      let unchanged = case old {
        Some(mark) -> mark.seq == seq && mark.brief == brief
        None -> False
      }
      case unchanged {
        True -> #(Pressed(insights.Skipped(insights.NoChange)), model)
        False -> #(
          Pressed(
            insights.Stored(seq:, brief:, at:, capping: case lowered {
              True -> insights.Lowered
              False -> insights.AsRequested
            }),
          ),
          Model(
            ..model,
            caught_up: dict.insert(
              model.caught_up,
              #(slot, reader),
              Mark(point.0, point.1, seq, brief),
            ),
            forged: forged_after(model.forged, #(slot, reader), old, sent.0),
          ),
        )
      }
    }
  }
}

/// Whether a reader's mark may now carry a forged time. A mark built on the
/// reader's old one at the same point inherits what the old one had; a mark with
/// no old one at the point is made by this press alone.
fn forged_after(
  forged: Dict(#(Int, Int), Nil),
  key: #(Int, Int),
  old: Option(Mark),
  skew: Int,
) -> Dict(#(Int, Int), Nil) {
  let inherited = case old {
    Some(_) -> dict.has_key(forged, key)
    None -> False
  }
  case inherited || skew != 0 {
    True -> dict.insert(forged, key, Nil)
    False -> dict.delete(forged, key)
  }
}

fn put_mark(
  model: Model,
  slot: Int,
  reader: Int,
  point: #(Int, Int),
  card: Int,
  kind: Option(Int),
  view: View,
) -> #(Answer, Model) {
  case dict.get(model.copies, slot) {
    Error(Nil) -> #(Marked(insights.Refused(insights.NoCopy)), model)
    Ok(held)
      if held.generation != point.0 || held.lineage != point.1 || view == Stale
    -> #(Marked(insights.Refused(insights.MarkStaleView)), model)
    Ok(_) -> {
      let mine =
        dict.get(model.marks, #(slot, reader)) |> result.unwrap(dict.new())
      case kind {
        Some(kind) -> #(
          Marked(insights.Marked(None)),
          Model(
            ..model,
            marks: dict.insert(
              model.marks,
              #(slot, reader),
              dict.insert(mine, card, #(point.0, kind)),
            ),
          ),
        )
        None -> #(
          Marked(insights.Cleared),
          Model(
            ..model,
            marks: dict.insert(
              model.marks,
              #(slot, reader),
              dict.delete(mine, card),
            ),
          ),
        )
      }
    }
  }
}

fn erase(
  model: Model,
  slot: Int,
  generation: Int,
  lineage: Int,
) -> #(Answer, Model) {
  let found = dict.get(model.copies, slot)
  case
    dict.get(model.registered, slot),
    older_than_stored(found, generation, lineage)
  {
    Error(Nil), _ -> #(Erased(insights.EraseNoSuchSession), model)
    Ok(Away), _ -> #(Erased(insights.EraseMovedAway), model)
    Ok(_), True -> #(Erased(insights.Superseded), model)
    Ok(_), False -> {
      let revision = case found {
        Ok(held) -> held.revision + 1
        Error(Nil) -> 1
      }
      let ceiling = case dict.get(model.ceiling, slot) {
        Ok(highest) ->
          case pair_at_least(#(generation, lineage), highest) {
            True -> #(generation, lineage)
            False -> highest
          }
        Error(Nil) -> #(generation, lineage)
      }
      #(
        Erased(insights.Erased(revision)),
        Model(
          ..model,
          copies: dict.insert(
            model.copies,
            slot,
            Copy(
              generation:,
              lineage:,
              revision:,
              status: insights.Off,
              covers: None,
            ),
          ),
          caught_up: drop_slot(model.caught_up, slot),
          marks: drop_slot(model.marks, slot),
          forged: drop_slot(model.forged, slot),
          peak: dict.insert(model.peak, slot, #(0, 0)),
          ceiling: dict.insert(model.ceiling, slot, ceiling),
        ),
      )
    }
  }
}

// --- running a command on the catalogue -------------------------------------

/// The nonce a command carries: the stored row's, or a well-formed one that no
/// row has, standing for the nonce of a row that was removed and written again.
/// The two tests of a reused id in `insights_test` use a real old nonce.
fn nonce_in(view: View, current: String) -> String {
  case view {
    Current -> current
    Stale -> fx.no_nonce
  }
}

fn session(slot: Int) -> String {
  fx.registration(8000 + slot).id
}

fn reader_of(sut: Sut, index: Int) -> access.Principal {
  let assert Ok(found) = list.drop(sut.readers, index % 2) |> list.first
    as "the reader pool has two readers"
  found
}

fn held(sut: Sut, slot: Int, reader: Int) -> fx.Who {
  fx.Who(session(slot), reader_of(sut, reader).id)
}

/// A move's op, one for each session, since a session has one move at a time.
fn move_op(slot: Int) -> String {
  "move-" <> int.to_string(slot)
}

fn card(index: Int) -> String {
  "card-" <> int.to_string(index % 3)
}

fn kind_of(kind: Int) -> insights.Mark {
  case kind % 3 {
    0 -> insights.Useful
    1 -> insights.Noise
    _ -> insights.Wrong
  }
}

/// A good copy with exactly one value made bad, as the model's `write_bad`
/// names it.
fn bad_copy(generation: Int, lineage: Int, field: Int) -> insights.Copy {
  let good = fx.copy(generation, lineage, 3, 1)

  case field {
    0 -> insights.Copy(..good, model: Some(""))
    1 -> insights.Copy(..good, model: Some(string.repeat("m", 129)))
    2 -> insights.Copy(..good, newer_records: -1)
    3 -> insights.Copy(..good, covers: Some(insights.Covers("e", -1, 1, 1)))
    4 -> insights.Copy(..good, covers: Some(insights.Covers("e", 1, 1, 0)))
    5 -> insights.Copy(..good, written_at: 1_180_591_620_717_411_303_424)
    6 -> insights.Copy(..good, generation: -1)
    _ -> insights.Copy(..good, lineage: -1)
  }
}

fn perform(sut: Sut, model: Model, command: Command) -> Answer {
  let store = sut.store

  case command {
    Register(slot:) ->
      Catalogued(
        catalogue.reserve(store, fx.registration(8000 + slot))
        |> result.replace(Nil),
      )

    DeleteSession(slot:) ->
      Catalogued(catalogue.delete(store, session(slot)) |> result.replace(Nil))

    WriteCopy(slot:, generation:, lineage:, seq:, brief:) ->
      Copied(insights.write_copy(
        store,
        session(slot),
        fx.copy(generation, lineage, seq, brief),
      ))

    WriteBare(slot:, generation:, lineage:) ->
      Copied(insights.write_copy(
        store,
        session(slot),
        fx.copy_without_brief(generation, lineage),
      ))

    WriteBigCards(slot:, generation:, lineage:) ->
      Copied(insights.write_copy(
        store,
        session(slot),
        insights.Copy(
          ..fx.copy(generation, lineage, 1, 1),
          cards: string.repeat("c", insights.cards_limit + 1),
        ),
      ))

    WriteBad(slot:, generation:, lineage:, field:) ->
      Copied(insights.write_copy(
        store,
        session(slot),
        bad_copy(generation, lineage, field % 8),
      ))

    Press(slot:, reader:, generation:, lineage:, seq:, brief:, skew:, view:) -> {
      let who = held(sut, slot, reader)
      let honest = fx.press_of(store, who, generation, lineage, seq, brief)
      let sent =
        insights.Press(
          ..honest,
          nonce: nonce_in(view, honest.nonce),
          at: honest.at + skew * 90_000,
        )
      let assert Ok([answer]) = insights.press(store, [sent])
      Pressed(answer)
    }

    PutMark(slot:, reader:, generation:, lineage:, card: index, kind:, view:) -> {
      let who = held(sut, slot, reader)
      Marked(fx.mark_of_view(
        store,
        who,
        generation:,
        lineage:,
        nonce: nonce_in(view, fx.nonce_of(store, who)),
        change: insights.Put(card(index), kind_of(kind)),
        marked_at: model.ticks,
      ))
    }

    ClearMark(slot:, reader:, generation:, lineage:, card: index, view:) -> {
      let who = held(sut, slot, reader)
      Marked(fx.mark_of_view(
        store,
        who,
        generation:,
        lineage:,
        nonce: nonce_in(view, fx.nonce_of(store, who)),
        change: insights.Clear(card(index)),
        marked_at: model.ticks,
      ))
    }

    Erase(slot:, generation:, lineage:) ->
      Erased(insights.erase(
        store,
        session(slot),
        insights.Stub(generation, lineage, model.ticks),
      ))

    BeginMove(slot:) ->
      Catalogued(
        catalogue.begin_move(
          store,
          session(slot),
          op: move_op(slot),
          to: "peer",
        )
        |> result.replace(Nil),
      )

    FinishMove(slot:) ->
      Catalogued(
        catalogue.finish_move(store, session(slot), op: move_op(slot))
        |> result.replace(Nil),
      )

    ImportBack(slot:) ->
      Catalogued(
        catalogue.import_session(
          store,
          session(slot),
          op: "back-" <> int.to_string(model.ticks),
          from: "peer",
        )
        |> result.replace(Nil),
      )

    AbortMove(slot:) ->
      Catalogued(
        catalogue.abort_move(store, session(slot), op: move_op(slot))
        |> result.replace(Nil),
      )

    Reopen -> Done
  }
}

/// The family a command belongs to, which names the violation when its answer
/// is wrong, so shrinking a bad copy answer never slides into a bad mark.
fn family(command: Command) -> String {
  case command {
    Register(..)
    | DeleteSession(..)
    | BeginMove(..)
    | FinishMove(..)
    | ImportBack(..)
    | AbortMove(..) -> "catalogue-answer"
    WriteCopy(..) | WriteBare(..) | WriteBigCards(..) | WriteBad(..) ->
      "copy-answer"
    Press(..) -> "press-answer"
    PutMark(..) | ClearMark(..) -> "mark-answer"
    Erase(..) -> "erase-answer"
    Reopen -> "reopen"
  }
}

fn reopen(sut: Sut) -> Result(Sut, statem.Violation) {
  case catalogue.close(sut.store), catalogue.open(sut.path) {
    Ok(Nil), Ok(store) -> Ok(Sut(..sut, store:))
    Error(error), _ -> fail("reopen", "close failed: " <> string.inspect(error))
    _, Error(error) -> fail("reopen", "open failed: " <> string.inspect(error))
  }
}

fn execute(
  sut: Sut,
  model: Model,
  command: Command,
) -> Result(Sut, statem.Violation) {
  let #(expected, after) = step(model, command)

  use sut <- result.try(case command {
    Reopen -> reopen(sut)
    _ -> Ok(sut)
  })
  let observed = case command {
    Reopen -> Done
    _ -> perform(sut, model, command)
  }
  // The model answers every time as 0, so the answer is compared without it,
  // and the time the answer reported is checked against the row it was stored
  // in. The properties on the time itself are in `check_times`.
  let #(observed, reported) = without_stored_time(observed)
  use Nil <- result.try(agree(
    family(command),
    string.inspect(command),
    expected,
    observed,
  ))
  use Nil <- result.try(case command, reported {
    Press(slot:, reader:, ..), Some(at) -> {
      let stored = case fx.view(sut.store, held(sut, slot, reader)) {
        Ok(Some(read)) -> read.caught_up
        Ok(None) | Error(_) -> None
      }

      // The answer must say what the row now holds.
      case stored {
        Some(mark) if mark.at == at -> Ok(Nil)
        _ ->
          fail("time-reported", "a press answered a time the row does not hold")
      }
    }
    _, _ -> Ok(Nil)
  })
  audit(sut, after)
}

/// An answer with a stored time replaced by 0, and the time it carried.
fn without_stored_time(answer: Answer) -> #(Answer, Option(Int)) {
  case answer {
    Pressed(insights.Stored(seq:, brief:, at:, capping:)) -> #(
      Pressed(insights.Stored(seq:, brief:, at: 0, capping:)),
      Some(at),
    )
    Pressed(_) | Copied(_) | Marked(_) | Erased(_) | Catalogued(_) | Done -> #(
      answer,
      None,
    )
  }
}

// --- reading everything back ------------------------------------------------

fn slots() -> List(Int) {
  [0, 1, 2]
}

fn count(store: Catalogue, table: String, id: String) -> Int {
  let assert Ok([n]) =
    catalogue.query(store, #(
      "SELECT COUNT(*) FROM " <> table <> " WHERE session_id = ?",
      [dev.ParamString(id)],
      decode.at([0], decode.int),
    ))
  n
}

fn expected_marks(
  model: Model,
  slot: Int,
  reader: Int,
) -> List(insights.LineMark) {
  dict.get(model.marks, #(slot, reader))
  |> result.unwrap(dict.new())
  |> dict.to_list
  |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
  |> list.map(fn(entry) {
    insights.LineMark(card(entry.0), entry.1.0, kind_of(entry.1.1), 0)
  })
}

fn without_time(marks: List(insights.LineMark)) -> List(insights.LineMark) {
  list.map(marks, fn(mark) { insights.LineMark(..mark, marked_at: 0) })
}

fn audit(sut: Sut, model: Model) -> Result(Sut, statem.Violation) {
  use seen <- result.try(
    list.try_fold(slots(), sut.seen, fn(seen, slot) {
      audit_slot(sut, model, seen, slot)
    }),
  )
  Ok(Sut(..sut, seen:))
}

fn audit_slot(
  sut: Sut,
  model: Model,
  seen: Dict(#(Int, Int), Mark),
  slot: Int,
) -> Result(Dict(#(Int, Int), Mark), statem.Violation) {
  let id = session(slot)
  let rows = #(
    count(sut.store, "catalogue_insight_copies", id),
    count(sut.store, "catalogue_insight_caught_up", id),
    count(sut.store, "catalogue_insight_marks", id),
  )

  // Property 5: a session that is gone or was given away leaves no row.
  use Nil <- result.try(case dict.get(model.registered, slot) {
    Error(Nil) | Ok(Away) ->
      agree("rows-left-behind", "rows of session " <> id, #(0, 0, 0), rows)
    Ok(Here) | Ok(Moving) | Ok(Back) -> Ok(Nil)
  })

  case dict.get(model.copies, slot) {
    Error(Nil) -> audit_without_copy(sut, seen, slot, rows)
    Ok(copy) -> audit_with_copy(sut, model, seen, slot, copy)
  }
}

fn audit_without_copy(
  sut: Sut,
  seen: Dict(#(Int, Int), Mark),
  slot: Int,
  rows: #(Int, Int, Int),
) -> Result(Dict(#(Int, Int), Mark), statem.Violation) {
  // Property 3: with no copy there is no place and no mark.
  use Nil <- result.try(agree(
    "mark-outlives",
    "rows of session " <> int.to_string(slot) <> " with no copy",
    #(0, 0, 0),
    rows,
  ))
  use Nil <- result.try(agree(
    "copy-state",
    "view of session " <> int.to_string(slot),
    Ok(False),
    fx.view(sut.store, held(sut, slot, 0))
      |> result.map(option.is_some),
  ))
  Ok(dict.filter(seen, fn(key, _) { key.0 != slot }))
}

fn audit_with_copy(
  sut: Sut,
  model: Model,
  seen: Dict(#(Int, Int), Mark),
  slot: Int,
  copy: Copy,
) -> Result(Dict(#(Int, Int), Mark), statem.Violation) {
  let label = "copy of session " <> int.to_string(slot)
  let assert Ok(Some(read)) = fx.view(sut.store, held(sut, slot, 0))
    as "the model has a copy, so the catalogue must have one"

  use Nil <- result.try(
    agree(
      "copy-state",
      label,
      #(
        copy.generation,
        copy.lineage,
        copy.revision,
        copy.status,
        option.map(copy.covers, fn(covers) { covers }),
      ),
      #(
        read.row.generation,
        read.row.lineage,
        read.row.revision,
        read.row.status,
        option.map(read.row.covers, fn(covers) { #(covers.seq, covers.brief) }),
      ),
    ),
  )

  // Property 4: the stored point is the highest any accepted write carried.
  use Nil <- result.try(
    agree(
      "write-overwrote",
      label <> " point",
      dict.get(model.ceiling, slot) |> result.unwrap(#(-1, -1)),
      #(read.row.generation, read.row.lineage),
    ),
  )

  use seen <- result.try(
    list.try_fold([0, 1], seen, fn(seen, reader) {
      audit_reader(sut, model, seen, slot, reader, read)
    }),
  )
  Ok(seen)
}

fn audit_reader(
  sut: Sut,
  model: Model,
  seen: Dict(#(Int, Int), Mark),
  slot: Int,
  reader: Int,
  read: insights.ViewRead,
) -> Result(Dict(#(Int, Int), Mark), statem.Violation) {
  let label =
    "reader " <> int.to_string(reader) <> " of session " <> int.to_string(slot)
  let key = #(slot, reader)
  let assert Ok(Some(mine)) = fx.view(sut.store, held(sut, slot, reader))
    as "the copy is there"
  let stored =
    option.map(mine.caught_up, fn(mark) {
      Mark(mark.generation, mark.lineage, mark.seq, mark.brief)
    })
  use Nil <- result.try(check_times(read, mine.caught_up, label))
  use Nil <- result.try(check_honest_time(model, key, mine.caught_up, label))

  use Nil <- result.try(agree(
    "caught-up-state",
    label,
    dict.get(model.caught_up, key) |> option.from_result,
    stored,
  ))
  let assert Ok(line_marks) = fx.marks(sut.store, held(sut, slot, reader))
    as "the marks read"
  use Nil <- result.try(agree(
    "line-marks-state",
    label,
    expected_marks(model, slot, reader),
    without_time(line_marks)
      |> list.sort(fn(a, b) { string.compare(a.card_id, b.card_id) }),
  ))

  use Nil <- result.try(check_mark_properties(
    read,
    seen,
    key,
    stored,
    line_marks,
    label,
  ))
  Ok(case stored {
    Some(mark) -> dict.insert(seen, key, mark)
    None -> dict.delete(seen, key)
  })
}

/// The properties of a stored time, which hold whatever rule chose it. A record
/// at store sequence `n` has time 1000 plus `n` in these fixtures, and a forged
/// press time is far later than any record's.
///
/// - `time-after-covered`: a mark at the copy's point is never labelled later
///   than the copy's newest covered record.
/// - `time-of-covered`: a mark whose sequence is the copy's covered sequence is
///   labelled with the copy's time for it.
/// - `time-before-record`: a label is never earlier than the time of the record
///   at its own sequence, so nothing is labelled as older than it is.
fn check_times(
  read: insights.ViewRead,
  stored: Option(insights.CaughtUp),
  label: String,
) -> Result(Nil, statem.Violation) {
  case stored, read.row.covers {
    Some(mark), Some(covers)
      if mark.generation == read.row.generation
      && mark.lineage == read.row.lineage
    ->
      case
        mark.at <= covers.at,
        mark.seq != covers.seq || mark.at == covers.at,
        mark.at >= 1000 + mark.seq
      {
        True, True, True -> Ok(Nil)
        False, _, _ ->
          fail("time-after-covered", label <> ": " <> string.inspect(mark))
        True, False, _ ->
          fail("time-of-covered", label <> ": " <> string.inspect(mark))
        True, True, False ->
          fail("time-before-record", label <> ": " <> string.inspect(mark))
      }
    _, _ -> Ok(Nil)
  }
}

/// `time-honest`: a reader who never sent a forged time, since their mark was
/// last made from nothing, has exactly the time of the record at the mark's
/// sequence. The checks above only bound a time; this one pins it for the
/// readers that sent nothing to bound.
fn check_honest_time(
  model: Model,
  key: #(Int, Int),
  stored: Option(insights.CaughtUp),
  label: String,
) -> Result(Nil, statem.Violation) {
  case stored, dict.has_key(model.forged, key) {
    Some(mark), False if mark.at != 1000 + mark.seq ->
      fail("time-honest", label <> ": " <> string.inspect(mark))
    _, _ -> Ok(Nil)
  }
}

fn check_mark_properties(
  read: insights.ViewRead,
  seen: Dict(#(Int, Int), Mark),
  key: #(Int, Int),
  stored: Option(Mark),
  line_marks: List(insights.LineMark),
  label: String,
) -> Result(Nil, statem.Violation) {
  let point = #(read.row.generation, read.row.lineage)

  // Property 1: at one point neither number falls between two reads.
  use Nil <- result.try(case stored, dict.get(seen, key) {
    Some(now), Ok(before)
      if now.generation == before.generation && now.lineage == before.lineage
    ->
      case now.seq >= before.seq && now.brief >= before.brief {
        True -> Ok(Nil)
        False ->
          fail(
            "mark-went-back",
            label
              <> ": "
              <> string.inspect(before)
              <> " fell to "
              <> string.inspect(now),
          )
      }
    _, _ -> Ok(Nil)
  })

  // Property 2: at the copy's own point a mark covers no more than the copy.
  use Nil <- result.try(case stored, read.row.covers {
    Some(now), Some(covers)
      if now.generation == point.0 && now.lineage == point.1
    ->
      case now.seq <= covers.seq && now.brief <= covers.brief {
        True -> Ok(Nil)
        False ->
          fail(
            "mark-over-copy",
            label
              <> ": "
              <> string.inspect(now)
              <> " over "
              <> string.inspect(covers),
          )
      }
    _, _ -> Ok(Nil)
  })

  // Property 3: nothing refers to a point above the copy's.
  use Nil <- result.try(case stored {
    Some(now) ->
      case pair_at_least(point, #(now.generation, now.lineage)) {
        True -> Ok(Nil)
        False -> fail("mark-outlives", label <> ": caught-up above its copy")
      }
    None -> Ok(Nil)
  })
  case
    list.all(line_marks, fn(mark) { mark.generation <= read.row.generation })
  {
    True -> Ok(Nil)
    False -> fail("mark-outlives", label <> ": a line mark above its copy")
  }
}

// --- generation -------------------------------------------------------------

fn slot() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 2)
}

fn reader() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 1)
}

fn point_part() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 2)
}

fn seq() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 6)
}

fn brief() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 1, to: 3)
}

fn card_index() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 2)
}

/// The generator reads the model, never the catalogue, and aims some draws at
/// the copy's own point so that a press or a mark is often current.
fn command(model: Model) -> qcheck.Generator(Command) {
  let current =
    dict.to_list(model.copies)
    |> list.map(fn(entry) {
      #(entry.0, { entry.1 }.generation, { entry.1 }.lineage)
    })

  let aimed = case current {
    [] -> []
    [first, ..rest] -> [
      #(10, qcheck.from_generators(aim_press(first), list.map(rest, aim_press))),
      #(8, qcheck.from_generators(aim_mark(first), list.map(rest, aim_mark))),
    ]
  }

  // Random indices rarely line a move, an import and a late write up with the
  // session each one is about, so these draws read the model for it.
  let away = slots_where(model, Away)
  let here = slots_where(model, Here)
  let moving = slots_where(model, Moving)
  let moves =
    list.flatten([
      from_slots(away, 6, ImportBack),
      from_slots(away, 3, DeleteSession),
      from_slots(away, 3, fn(slot) { WriteCopy(slot, 0, 0, 1, 1) }),
      from_slots(away, 2, fn(slot) { Erase(slot, 1, 0) }),
      from_slots(here, 3, BeginMove),
      from_slots(moving, 5, FinishMove),
      from_slots(moving, 2, AbortMove),
      from_slots(moving, 4, fn(slot) { WriteCopy(slot, 0, 0, 3, 1) }),
      from_slots(moving, 2, DeleteSession),
    ])

  qcheck.from_weighted_generators(
    #(6, qcheck.map(slot(), Register)),
    list.append(list.append(aimed, moves), [
      #(
        10,
        qcheck.map5(
          slot(),
          point_part(),
          point_part(),
          seq(),
          brief(),
          WriteCopy,
        ),
      ),
      #(2, qcheck.map3(slot(), point_part(), point_part(), WriteBare)),
      #(1, qcheck.map3(slot(), point_part(), point_part(), WriteBigCards)),
      #(
        2,
        qcheck.map4(
          slot(),
          point_part(),
          point_part(),
          qcheck.bounded_int(from: 0, to: 7),
          WriteBad,
        ),
      ),
      #(
        4,
        qcheck.map3(
          qcheck.tuple6(
            slot(),
            reader(),
            point_part(),
            point_part(),
            seq(),
            brief(),
          ),
          skew(),
          view(),
          fn(six, skew, view) {
            Press(six.0, six.1, six.2, six.3, six.4, six.5, skew, view)
          },
        ),
      ),
      #(
        3,
        qcheck.map2(
          qcheck.tuple6(
            slot(),
            reader(),
            point_part(),
            point_part(),
            card_index(),
            qcheck.bounded_int(from: 0, to: 2),
          ),
          view(),
          fn(six, view) {
            PutMark(six.0, six.1, six.2, six.3, six.4, six.5, view)
          },
        ),
      ),
      #(
        2,
        qcheck.map6(
          slot(),
          reader(),
          point_part(),
          point_part(),
          card_index(),
          view(),
          ClearMark,
        ),
      ),
      #(3, qcheck.map3(slot(), point_part(), point_part(), Erase)),
      #(2, qcheck.map(slot(), DeleteSession)),
      #(2, qcheck.map(slot(), BeginMove)),
      #(2, qcheck.map(slot(), FinishMove)),
      #(2, qcheck.map(slot(), ImportBack)),
      #(1, qcheck.map(slot(), AbortMove)),
      #(1, qcheck.return(Reopen)),
    ]),
  )
}

fn slots_where(model: Model, custody: Custody) -> List(Int) {
  list.filter(slots(), fn(slot) {
    dict.get(model.registered, slot) == Ok(custody)
  })
}

// A generator that picks one of the slots, or nothing when there are none.
fn from_slots(
  pool: List(Int),
  weight: Int,
  make: fn(Int) -> Command,
) -> List(#(Int, qcheck.Generator(Command))) {
  case pool {
    [] -> []
    [first, ..rest] -> [
      #(
        weight,
        qcheck.from_generators(
          qcheck.return(make(first)),
          list.map(rest, fn(slot) { qcheck.return(make(slot)) }),
        ),
      ),
    ]
  }
}

fn aim_press(entry: #(Int, Int, Int)) -> qcheck.Generator(Command) {
  qcheck.map5(reader(), seq(), brief(), skew(), view(), fn(r, s, b, k, v) {
    Press(entry.0, r, entry.1, entry.2, s, b, k, v)
  })
}

/// One command in four carries the nonce of a row that is not the stored one.
fn view() -> qcheck.Generator(View) {
  qcheck.from_weighted_generators(#(3, qcheck.return(Current)), [
    #(1, qcheck.return(Stale)),
  ])
}

/// One press in four carries a forged time.
fn skew() -> qcheck.Generator(Int) {
  qcheck.from_weighted_generators(#(3, qcheck.return(0)), [
    #(1, qcheck.return(1)),
  ])
}

fn aim_mark(entry: #(Int, Int, Int)) -> qcheck.Generator(Command) {
  qcheck.map4(
    reader(),
    card_index(),
    qcheck.bounded_int(from: 0, to: 3),
    view(),
    fn(r, c, k, v) {
      case k {
        3 -> ClearMark(entry.0, r, entry.1, entry.2, c, v)
        _ -> PutMark(entry.0, r, entry.1, entry.2, c, k, v)
      }
    },
  )
}

/// Which commands mean something in a model. A move needs a session that is
/// here, an import one that was given away, and a copy written at the point
/// the session already has must not cover less than that point already did,
/// which is what the machine guarantees (A3 and A4).
fn admit(model: Model, command: Command) -> statem.Admission {
  case command {
    BeginMove(slot:) ->
      case dict.get(model.registered, slot) {
        Ok(Here) | Ok(Back) -> statem.Admit
        Ok(Moving) | Ok(Away) | Error(Nil) -> statem.Reject
      }
    FinishMove(slot:) | AbortMove(slot:) ->
      case dict.get(model.registered, slot) {
        Ok(Moving) -> statem.Admit
        Ok(Here) | Ok(Back) | Ok(Away) | Error(Nil) -> statem.Reject
      }
    ImportBack(slot:) ->
      case dict.get(model.registered, slot) {
        Ok(Away) -> statem.Admit
        Ok(Here) | Ok(Moving) | Ok(Back) | Error(Nil) -> statem.Reject
      }
    WriteCopy(slot:, generation:, lineage:, seq:, brief:) ->
      admit_coverage(model, slot, generation, lineage, Some(#(seq, brief)))
    WriteBare(..)
    | WriteBigCards(..)
    | WriteBad(..)
    | Register(..)
    | DeleteSession(..)
    | Press(..)
    | PutMark(..)
    | ClearMark(..)
    | Erase(..)
    | Reopen -> statem.Admit
  }
}

fn admit_coverage(
  model: Model,
  slot: Int,
  generation: Int,
  lineage: Int,
  covers: Option(#(Int, Int)),
) -> statem.Admission {
  case dict.get(model.copies, slot), dict.get(model.peak, slot), covers {
    Ok(held), Ok(peak), Some(now)
      if held.generation == generation && held.lineage == lineage
    ->
      case now.0 >= peak.0 && now.1 >= peak.1 {
        True -> statem.Admit
        False -> statem.Reject
      }
    _, _, _ -> statem.Admit
  }
}

fn new_sut() -> Sut {
  let path = fx.path("model")
  let assert Ok(store) = catalogue.open(path) as "the catalogue opens"
  let readers = [fx.principal(store, "alice"), fx.principal(store, "bob")]
  Sut(store:, path:, readers:, seen: dict.new())
}

fn insights_spec() -> statem.Spec(Model, Command, Sut) {
  statem.Spec(
    initial: empty(),
    command:,
    precondition: admit,
    next_model: fn(model, command) { step(model, command).1 },
    new_sut:,
    execute:,
    // A last close and reopen proves the final state is what the disk holds.
    finish: fn(sut, model) {
      use reopened <- result.try(reopen(sut))
      audit(reopened, model)
      |> result.map(fn(_) { Nil })
      |> fn(verdict) {
        let _closed = catalogue.close(reopened.store)
        verdict
      }
    },
    teardown: fn(sut) {
      let _closed = catalogue.close(sut.store)
      Nil
    },
  )
}

fn insights_config(seed: Int) -> statem.Config {
  statem.default_config(seed:)
  |> statem.with_test_count(sequence_count)
  |> statem.with_max_commands(sequence_length)
}

/// The five seeds, each a run of 60 histories of up to 40 commands against a
/// real catalogue, under a minute's deadline. They take about 3.3 seconds on a
/// quiet machine, and the signoff container, which runs its lanes side by side,
/// took them past eunit's five-second default on two runs in a row.
pub fn the_insights_tables_follow_the_model_through_random_histories_test_() -> EunitTest {
  Timeout(60, every_seed_follows_the_model)
}

/// Runs each seed's histories, and fails with statem's whole report.
fn every_seed_follows_the_model() -> Nil {
  list.each(sequence_seeds, fn(seed) {
    case statem.check(insights_spec(), insights_config(seed)) {
      Ok(Nil) -> Nil
      Error(failure) -> {
        // The panic message is cut short in the runner's output, so the whole
        // report goes to standard error first.
        let report =
          statem.report(failure, fn(command) { string.inspect(command) })
        io.println_error(report)
        panic as report
      }
    }
  })
}

type Seen {
  Seen(before: Model, command: Command, answer: Answer)
}

/// Whether a copy write was drawn for a session that was in the middle of a
/// move, which still takes writes.
fn custody_is_moving(model: Model, command: Command) -> Bool {
  case command {
    WriteCopy(slot:, ..) -> dict.get(model.registered, slot) == Ok(Moving)
    _ -> False
  }
}

/// Whether the model's copy for a slot is at the point a command names.
fn at_stored_point(
  model: Model,
  slot: Int,
  generation: Int,
  lineage: Int,
) -> Bool {
  case dict.get(model.copies, slot) {
    Ok(held) -> held.generation == generation && held.lineage == lineage
    Error(Nil) -> False
  }
}

fn drawn_commands() -> List(Seen) {
  let runs =
    list.flat_map(sequence_seeds, fn(seed) {
      int.range(0, sequence_count, [], fn(runs, run) { [#(seed, run), ..runs] })
    })

  list.flat_map(runs, fn(drawn) {
    let spec = insights_spec()
    statem.commands(spec, insights_config(drawn.0), drawn.1)
    |> list.fold(#(spec.initial, []), fn(state, command) {
      let #(model, seen) = state
      let #(answer, next) = step(model, command)
      #(next, [Seen(before: model, command:, answer:), ..seen])
    })
    |> fn(done) { done.1 }
  })
}

/// A property that cannot reach a case proves nothing about it, so the
/// generator is asked whether the runs it checks draw each answer the model
/// specifies: a copy written, one refused as stale, one too large, a press
/// that stores, one that lowers, one that changes nothing, one refused as
/// stale, a mark set and cleared, a cleanup that erases and one that is
/// superseded, a session deleted, moved away and taken back.
pub fn the_generator_reaches_every_answer_the_model_specifies_test() {
  let drawn = drawn_commands()
  let reached = fn(wanted: fn(Answer) -> Bool) {
    list.any(drawn, fn(seen) { wanted(seen.answer) })
  }
  assert reached(fn(a) {
    case a {
      Copied(insights.Written(_)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) { a == Copied(insights.Stale) })
  assert reached(fn(a) {
    case a {
      Copied(insights.Invalid(_, insights.Replaced(_))) -> True
      _ -> False
    }
  })
  assert reached(fn(a) {
    a == Copied(insights.Invalid(insights.Generation, insights.NoPoint))
  })
  assert reached(fn(a) {
    case a {
      Copied(insights.Invalid(_, insights.ReplacementStale)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) {
    case a {
      Copied(insights.CopyTooLarge(..)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) {
    case a {
      Pressed(insights.Stored(..)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) {
    case a {
      Pressed(insights.Stored(capping: insights.Lowered, ..)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) { a == Pressed(insights.Skipped(insights.NoChange)) })
  assert reached(fn(a) { a == Pressed(insights.Skipped(insights.StaleView)) })
  assert reached(fn(a) { a == Marked(insights.Marked(None)) })
  assert reached(fn(a) { a == Marked(insights.Cleared) })
  assert reached(fn(a) { a == Marked(insights.Refused(insights.MarkStaleView)) })
  assert reached(fn(a) {
    case a {
      Erased(insights.Erased(_)) -> True
      _ -> False
    }
  })
  assert reached(fn(a) { a == Erased(insights.Superseded) })
  assert reached(fn(a) { a == Catalogued(Error(catalogue.Conflict)) })
  assert reached(fn(a) { a == Copied(insights.MovedAway) })
  assert reached(fn(a) { a == Erased(insights.EraseMovedAway) })

  // A press or a mark at the stored point, sent with the nonce of another row,
  // is what the nonce check refuses; the point alone would have let it in.
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      Press(slot:, generation:, lineage:, view: Stale, ..),
        Pressed(insights.Skipped(insights.StaleView))
      -> at_stored_point(seen.before, slot, generation, lineage)
      _, _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      PutMark(slot:, generation:, lineage:, view: Stale, ..),
        Marked(insights.Refused(insights.MarkStaleView))
      | ClearMark(slot:, generation:, lineage:, view: Stale, ..),
        Marked(insights.Refused(insights.MarkStaleView))
      -> at_stored_point(seen.before, slot, generation, lineage)
      _, _ -> False
    }
  })

  // The same press with the current nonce is accepted, so the refusal above is
  // the nonce's and not a side effect of the generator's points.
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      Press(slot:, generation:, lineage:, view: Current, ..),
        Pressed(insights.Stored(..))
      -> at_stored_point(seen.before, slot, generation, lineage)
      _, _ -> False
    }
  })

  // A press that keeps the time the reader's mark had: it stores a new brief
  // number at the same point and the same sequence, so the old time stays.
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      Press(slot:, reader:, generation:, lineage:, ..),
        Pressed(insights.Stored(seq:, ..))
      ->
        case dict.get(seen.before.caught_up, #(slot, reader)) {
          Ok(old) ->
            old.generation == generation
            && old.lineage == lineage
            && old.seq == seq
          Error(Nil) -> False
        }
      _, _ -> False
    }
  })

  // A press with a forged time that is stored, and one that is not the covered
  // record, so the forged time has something to be clamped to.
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      Press(slot:, skew: 1, ..), Pressed(insights.Stored(seq:, ..)) ->
        case dict.get(seen.before.copies, slot) {
          Ok(Copy(covers: Some(covers), ..)) -> covers.0 != seq
          _ -> False
        }
      _, _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      Press(skew: 0, view: Current, ..), Pressed(insights.Stored(..)) -> True
      _, _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command {
      BeginMove(..) -> True
      _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command {
      FinishMove(..) -> True
      _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command, seen.answer {
      WriteCopy(..), Copied(insights.Written(_)) ->
        custody_is_moving(seen.before, seen.command)
      _, _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command {
      ImportBack(..) -> True
      _ -> False
    }
  })
  assert list.any(drawn, fn(seen) {
    case seen.command {
      Reopen -> True
      _ -> False
    }
  })
}
