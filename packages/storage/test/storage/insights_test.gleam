//// The insights copy, the caught-up marks and the line marks, one rule at a
//// time, over real SQLite files.
////
//// `insights_model_test` runs random sequences against a model; this module
//// pins each rule of protocol-change/135 sections 4, 5 and 8 with an example
//// that names it, so a failing test says which rule broke.

import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import parrot/dev
import storage/catalogue.{type Catalogue}
import storage/insights
import storage/sql
import support/insight_fixtures as fx

// --- the copy ---------------------------------------------------------------

pub fn a_first_write_creates_revision_one_and_each_accepted_write_adds_one_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-revision"), 1, 10)

  assert insights.write_copy(store, record.id, fx.copy(0, 0, 5, 1))
    == insights.Written(1)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 6, 1))
    == insights.Written(2)
  assert insights.write_copy(store, record.id, fx.copy(0, 1, 6, 2))
    == insights.Written(3)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_copy_from_an_older_generation_or_lineage_never_replaces_a_newer_one_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-stale"), 1, 20)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(2, 3, 50, 4))
    == insights.Written(1)

  // A lower lineage, a lower generation with a higher lineage, and a lower
  // generation alone are each refused, and the stored row is untouched.
  assert insights.write_copy(store, record.id, fx.copy(2, 2, 99, 9))
    == insights.Stale
  assert insights.write_copy(store, record.id, fx.copy(1, 9, 99, 9))
    == insights.Stale
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 99, 9))
    == insights.Stale

  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.generation == 2
  assert read.row.lineage == 3
  assert read.row.revision == 1
  assert read.view == fx.copy(2, 3, 50, 4).view

  // A higher generation with a lower lineage is newer: the pair compares as a
  // tuple, so the generation decides first.
  assert insights.write_copy(store, record.id, fx.copy(3, 0, 1, 1))
    == insights.Written(2)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_late_copy_after_a_delete_does_not_bring_the_insights_back_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-late"), 1, 30)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 50, 4))
    == insights.Written(1)

  // "Delete insights" writes generation 1; a copy of generation 0 that was
  // still in flight then arrives.
  assert insights.erase(store, record.id, insights.Stub(1, 0, 100))
    == insights.Erased(2)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 60, 5))
    == insights.Stale

  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.status == insights.Off
  assert read.row.covers == None
  assert read.view == ""
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_write_for_a_session_nobody_registered_says_so_test() {
  let #(store, _) = fx.open_with_sessions(fx.path("copy-nosession"), 1, 40)
  assert insights.write_copy(store, "no-such-session", fx.copy(0, 0, 1, 1))
    == insights.NoSuchSession
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_copy_at_the_limit_is_stored_and_one_byte_over_is_stored_as_too_large_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-limit"), 1, 50)
  let held = fx.held_by_owner(store, record.id)
  let at_limit =
    insights.Copy(
      ..fx.copy(0, 0, 7, 1),
      view: string.repeat("v", insights.view_limit),
      cards: string.repeat("c", insights.cards_limit),
    )
  assert insights.write_copy(store, record.id, at_limit) == insights.Written(1)
  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.status == insights.Current
  assert string.length(read.view) == insights.view_limit

  // One byte more is never stored in part. The same call replaces the good
  // copy with the too_large state, so the old view cannot stay on screen.
  let over_view =
    insights.Copy(..at_limit, view: string.repeat("v", insights.view_limit + 1))
  assert insights.write_copy(store, record.id, over_view)
    == insights.CopyTooLarge(2, insights.ViewOver(insights.view_limit + 1))
  let assert Ok(Some(stub)) = fx.view(store, held)
  assert stub.row.status == insights.TooLarge
  assert stub.row.covers == None
  assert stub.view == ""
  let assert Ok([head]) = fx.heads(store, [held])
  assert head.cards == ""

  let over_cards =
    insights.Copy(
      ..at_limit,
      cards: string.repeat("c", insights.cards_limit + 1),
    )
  assert insights.write_copy(store, record.id, over_cards)
    == insights.CopyTooLarge(3, insights.CardsOver(insights.cards_limit + 1))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn the_size_is_counted_in_bytes_not_characters_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-bytes"), 1, 60)

  // Three-byte characters: a third of the limit in characters is over it.
  let wide =
    insights.Copy(
      ..fx.copy(0, 0, 1, 1),
      view: string.repeat("\u{20AC}", insights.view_limit / 3 + 1),
    )
  let assert insights.CopyTooLarge(_, insights.ViewOver(_)) =
    insights.write_copy(store, record.id, wide)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_caller_that_asks_for_the_too_large_state_gets_the_stub_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-asked"), 1, 70)
  let held = fx.held_by_owner(store, record.id)
  let asked = insights.Copy(..fx.copy(0, 0, 9, 2), status: insights.TooLarge)

  // The caller measured the size itself, so nothing was over and the write is
  // an ordinary one that stores the stub.
  assert insights.write_copy(store, record.id, asked) == insights.Written(1)
  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.status == insights.TooLarge
  assert read.row.covers == None
  assert read.view == ""
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_value_the_table_would_refuse_is_named_and_never_reaches_sql_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("copy-refused"), 1, 80)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 5, 1))
    == insights.Written(1)

  // A value with a bad generation or lineage has no point to write at, so it
  // is named, nothing is written and the revision does not move.
  let good = fx.copy(0, 0, 6, 1)
  list.each(
    [
      #(insights.Copy(..good, generation: -1), insights.Generation),
      #(insights.Copy(..good, generation: 2_147_483_648), insights.Generation),
      #(insights.Copy(..good, lineage: -1), insights.Lineage),
    ],
    fn(case_) {
      assert insights.write_copy(store, record.id, case_.0)
        == insights.Invalid(case_.1, insights.NoPoint)
    },
  )
  let assert Ok(Some(untouched)) = fx.view(store, held)
  assert untouched.row.revision == 1
  assert untouched.row.status == insights.Current

  assert insights.write_copy(
      store,
      record.id,
      insights.Copy(..good, model: Some(string.repeat("m", 128))),
    )
    == insights.Written(2)
  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.model == Some(string.repeat("m", 128))
  assert catalogue.close(store) == Ok(Nil)
}

const too_big_for_sqlite = 1_180_591_620_717_411_303_424

pub fn a_bad_value_is_replaced_by_a_failed_copy_in_the_same_call_for_every_field_test() {
  let bad_copies = [
    #(
      insights.Copy(..fx.copy(0, 0, 6, 1), model: Some(string.repeat("m", 129))),
      insights.Model,
    ),
    #(insights.Copy(..fx.copy(0, 0, 6, 1), model: Some("")), insights.Model),
    #(
      insights.Copy(..fx.copy(0, 0, 6, 1), newer_records: -1),
      insights.NewerRecords,
    ),
    #(
      insights.Copy(
        ..fx.copy(0, 0, 6, 1),
        covers: Some(insights.Covers("e", -1, 1, 1)),
      ),
      insights.Seq,
    ),
    #(
      insights.Copy(
        ..fx.copy(0, 0, 6, 1),
        covers: Some(insights.Covers("e", 1, 1, 0)),
      ),
      insights.Brief,
    ),
    #(
      insights.Copy(..fx.copy(0, 0, 6, 1), written_at: too_big_for_sqlite),
      insights.Time,
    ),
    #(
      insights.Copy(..fx.copy(0, 0, 6, 1), records_at: too_big_for_sqlite),
      insights.Time,
    ),
    #(
      insights.Copy(
        ..fx.copy(0, 0, 6, 1),
        covers: Some(insights.Covers("e", 1, too_big_for_sqlite, 1)),
      ),
      insights.Time,
    ),
    #(
      insights.Copy(..fx.copy(0, 0, 6, 1), newer_records: too_big_for_sqlite),
      insights.NewerRecords,
    ),
  ]

  list.index_map(bad_copies, fn(entry, index) {
    let assert #(store, [record]) =
      fx.open_with_sessions(
        fx.path("copy-failed-" <> int.to_string(index)),
        1,
        500 + index,
      )
    let held = fx.held_by_owner(store, record.id)
    assert insights.write_copy(store, record.id, fx.copy(0, 0, 5, 1))
      == insights.Written(1)

    // The bad copy is not stored. The same call replaces the current row with
    // a valid failed copy at the same point, which its answer reports.
    assert insights.write_copy(store, record.id, entry.0)
      == insights.Invalid(entry.1, insights.Replaced(2))
    let assert Ok(Some(now)) = fx.view(store, held)
    assert now.row.status == insights.Failed
    assert now.row.covers == None
    assert now.row.model == None
    assert now.row.newer_records == 0
    assert now.view == ""
    let assert Ok([head]) = fx.heads(store, [held])
    assert head.cards == ""

    // The next good copy replaces the failed one.
    assert insights.write_copy(store, record.id, fx.copy(0, 0, 7, 2))
      == insights.Written(3)
    let assert Ok(Some(again)) = fx.view(store, held)
    assert again.row.status == insights.Current
    assert catalogue.close(store) == Ok(Nil)
  })
  |> list.length
  |> fn(n) {
    assert n == 9
  }
}

pub fn a_failed_copy_obeys_the_same_guards_as_any_other_copy_test() {
  let assert #(store, [record, moved]) =
    fx.open_with_sessions(fx.path("copy-failed-guards"), 2, 520)
  let held = fx.held_by_owner(store, record.id)
  let bad = insights.Copy(..fx.copy(0, 0, 6, 1), model: Some(""))

  // An older point cannot replace a newer row.
  assert insights.write_copy(store, record.id, fx.copy(2, 3, 50, 4))
    == insights.Written(1)
  assert insights.write_copy(store, record.id, bad)
    == insights.Invalid(insights.Model, insights.ReplacementStale)
  let assert Ok(Some(newer)) = fx.view(store, held)
  assert newer.row.status == insights.Current
  assert newer.row.revision == 1

  // A point at the stored one replaces it.
  let same_point = insights.Copy(..bad, generation: 2, lineage: 3)
  assert insights.write_copy(store, record.id, same_point)
    == insights.Invalid(insights.Model, insights.Replaced(2))

  // A session that has moved away, and one that is not registered, are refused.
  let assert Ok(_) =
    catalogue.begin_move(store, moved.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, moved.id, op: "move-1")
  assert insights.write_copy(store, moved.id, bad)
    == insights.Invalid(insights.Model, insights.ReplacementMovedAway)
  assert insights.write_copy(store, "no-such-session", bad)
    == insights.Invalid(insights.Model, insights.ReplacementNoSuchSession)
  assert fx.view(store, fx.held_by_owner(store, moved.id)) == Ok(None)
  assert catalogue.close(store) == Ok(Nil)
}

// --- the caught-up mark -----------------------------------------------------

fn press(
  store: Catalogue,
  who: fx.Who,
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.Press {
  fx.press_of(store, who, generation, lineage, seq, brief)
}

fn pressed(
  store: Catalogue,
  held: fx.Who,
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.PressResult {
  let assert Ok([only]) =
    insights.press(store, [press(store, held, generation, lineage, seq, brief)])
  only
}

pub fn a_press_stores_the_request_and_a_later_one_raises_it_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-raise"), 1, 90)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  assert pressed(store, held, 0, 0, 40, 2)
    == insights.Stored(40, 2, 1040, insights.AsRequested)
  assert pressed(store, held, 0, 0, 90, 4)
    == insights.Stored(90, 4, 1090, insights.AsRequested)
  let assert Ok(Some(read)) = fx.view(store, held)
  let assert Some(mark) = read.caught_up
  assert mark.seq == 90
  assert mark.brief == 4
  assert catalogue.close(store) == Ok(Nil)
}

pub fn the_stored_time_is_the_copys_for_the_covered_record_the_old_marks_when_kept_and_the_replys_otherwise_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-at"), 1, 95)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  // Below the covered record the time is the one the reply gave for it.
  assert pressed(store, held, 0, 0, 40, 2)
    == insights.Stored(40, 2, 1040, insights.AsRequested)

  // A higher brief with a lower sequence keeps the old sequence and its time.
  assert pressed(store, held, 0, 0, 10, 3)
    == insights.Stored(40, 3, 1040, insights.AsRequested)

  // At the covered record, and above it, the copy's own time is stored, never
  // the caller's.
  assert pressed(store, held, 0, 0, 100, 3)
    == insights.Stored(100, 3, 1100, insights.AsRequested)
  assert pressed(store, held, 0, 0, 900, 4)
    == insights.Stored(100, 4, 1100, insights.Lowered)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_forged_later_time_is_stored_as_no_later_than_the_newest_covered_record_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-forged-at"), 1, 94)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  // A press below the covered record whose reply time is far in the future:
  // the stored time is the copy's `covers_at` and never the forged one.
  let forged =
    insights.Press(..fx.press_of(store, held, 0, 0, 40, 2), at: 9_999_999)
  assert insights.press(store, [forged])
    == Ok([insights.Stored(40, 2, 1100, insights.AsRequested)])

  // An honest time below the covered record's is kept as it was given.
  let honest = fx.press_of(store, held, 0, 0, 60, 3)
  assert insights.press(store, [honest])
    == Ok([insights.Stored(60, 3, 1060, insights.AsRequested)])
  assert catalogue.close(store) == Ok(Nil)
}

pub fn the_copys_time_wins_over_the_old_marks_when_both_name_the_covered_record_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-at-wins"), 1, 96)
  let held = fx.held_by_owner(store, record.id)
  let covering = fn(at: Int) {
    insights.Copy(
      ..fx.copy(0, 0, 100, 5),
      covers: Some(insights.Covers("entry-100", 100, at, 5)),
    )
  }
  assert insights.write_copy(store, record.id, covering(777))
    == insights.Written(1)
  assert pressed(store, held, 0, 0, 100, 2)
    == insights.Stored(100, 2, 777, insights.AsRequested)

  // The copy is rewritten with another time for the same record, and a later
  // press keeps the sequence: the copy's time is the one stored.
  assert insights.write_copy(store, record.id, covering(888))
    == insights.Written(2)
  assert pressed(store, held, 0, 0, 100, 3)
    == insights.Stored(100, 3, 888, insights.AsRequested)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_press_with_a_value_the_table_would_refuse_is_named_and_stores_nothing_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-refused"), 1, 97)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert pressed(store, held, -1, 0, 1, 1)
    == insights.Skipped(insights.BadPressValue(insights.Generation))
  assert pressed(store, held, 0, 0, -1, 1)
    == insights.Skipped(insights.BadPressValue(insights.Seq))
  assert pressed(store, held, 0, 0, 1, 0)
    == insights.Skipped(insights.BadPressValue(insights.Brief))
  assert fx.view(store, held)
    |> result.map(fn(read) { option.then(read, fn(r) { r.caught_up }) })
    == Ok(None)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_press_never_moves_either_number_back_at_one_point_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-monotone"), 1, 100)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert pressed(store, held, 0, 0, 80, 4)
    == insights.Stored(80, 4, 1080, insights.AsRequested)

  // A lower sequence and a lower brief change nothing.
  assert pressed(store, held, 0, 0, 50, 2)
    == insights.Skipped(insights.NoChange)
  assert pressed(store, held, 0, 0, 80, 4)
    == insights.Skipped(insights.NoChange)

  // A higher brief with a lower sequence keeps the sequence: neither number
  // goes down, and the one that rose is stored.
  assert pressed(store, held, 0, 0, 10, 5)
    == insights.Stored(80, 5, 1080, insights.AsRequested)
  let assert Ok(Some(read)) = fx.view(store, held)
  let assert Some(mark) = read.caught_up
  assert #(mark.seq, mark.brief) == #(80, 5)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_press_is_capped_at_the_copy_and_says_so_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-cap"), 1, 110)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  // The view the reader drew was newer than the copy now is: both numbers are
  // lowered to what the copy covers.
  assert pressed(store, held, 0, 0, 900, 50)
    == insights.Stored(100, 5, 1100, insights.Lowered)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_press_at_another_point_or_with_no_brief_or_no_copy_stores_nothing_test() {
  let assert #(store, [record, other]) =
    fx.open_with_sessions(fx.path("press-refusals"), 2, 120)
  let held = fx.held_by_owner(store, record.id)
  let held_other = fx.held_by_owner(store, other.id)
  assert pressed(store, held, 0, 0, 1, 1) == insights.Skipped(insights.Unknown)

  assert insights.write_copy(store, record.id, fx.copy(1, 2, 100, 5))
    == insights.Written(1)
  assert pressed(store, held, 1, 1, 10, 1)
    == insights.Skipped(insights.StaleView)
  assert pressed(store, held, 0, 2, 10, 1)
    == insights.Skipped(insights.StaleView)
  assert pressed(store, held, 2, 2, 10, 1)
    == insights.Skipped(insights.StaleView)

  assert insights.write_copy(store, other.id, fx.copy_without_brief(0, 0))
    == insights.Written(1)
  assert pressed(store, held_other, 0, 0, 10, 1)
    == insights.Skipped(insights.NoBrief)

  // Nothing was stored for either session.
  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.caught_up == None
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_new_point_replaces_the_old_mark_and_an_old_one_cannot_come_back_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-reset"), 1, 130)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert pressed(store, held, 0, 0, 100, 5)
    == insights.Stored(100, 5, 1100, insights.AsRequested)

  // After a rewind the lineage rises; a press at the new point stores a mark
  // that is lower in both numbers, because the old one no longer applies.
  assert insights.write_copy(store, record.id, fx.copy(0, 1, 30, 1))
    == insights.Written(2)
  assert pressed(store, held, 0, 1, 30, 1)
    == insights.Stored(30, 1, 1030, insights.AsRequested)

  // A press from the old view arrives late and is refused, and the mark at
  // the new point is untouched.
  assert pressed(store, held, 0, 0, 100, 5)
    == insights.Skipped(insights.StaleView)
  let assert Ok(Some(read)) = fx.view(store, held)
  let assert Some(mark) = read.caught_up
  assert #(mark.generation, mark.lineage, mark.seq, mark.brief)
    == #(0, 1, 30, 1)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_batch_answers_every_session_and_one_failure_does_not_fail_the_rest_test() {
  let assert #(store, [first, second, third]) =
    fx.open_with_sessions(fx.path("press-batch"), 3, 140)
  let owner = fx.owner(store)
  assert insights.write_copy(store, first.id, fx.copy(0, 0, 10, 1))
    == insights.Written(1)
  assert insights.write_copy(store, third.id, fx.copy(0, 0, 30, 3))
    == insights.Written(1)
  let held_first = fx.held(store, owner, first.id)
  let held_second = fx.held(store, owner, second.id)
  let held_third = fx.held(store, owner, third.id)

  // The middle session has no copy; the batch still stores the other two.
  let assert Ok(results) =
    insights.press(store, [
      press(store, held_first, 0, 0, 10, 1),
      press(store, held_second, 0, 0, 5, 1),
      press(store, held_third, 0, 0, 30, 3),
    ])
  assert results
    == [
      insights.Stored(10, 1, 1010, insights.AsRequested),
      insights.Skipped(insights.Unknown),
      insights.Stored(30, 3, 1030, insights.AsRequested),
    ]
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_batch_over_twenty_four_is_refused_whole_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-toomany"), 1, 150)
  let held = fx.held_by_owner(store, record.id)
  let many = list.repeat(press(store, held, 0, 0, 1, 1), 25)
  assert insights.press(store, many) == Error(insights.TooManyPresses(24))
  assert insights.press(store, list.repeat(press(store, held, 0, 0, 1, 1), 24))
    |> result_is_ok
  assert catalogue.close(store) == Ok(Nil)
}

fn result_is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

pub fn readers_have_marks_of_their_own_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("press-readers"), 1, 170)
  let alice = fx.principal(store, "alice")
  let bob = fx.principal(store, "bob")
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let held_alice = fx.held(store, alice, record.id)
  let held_bob = fx.held(store, bob, record.id)

  assert pressed(store, held_alice, 0, 0, 60, 3)
    == insights.Stored(60, 3, 1060, insights.AsRequested)
  let assert Ok(Some(seen_by_bob)) = fx.view(store, held_bob)
  assert seen_by_bob.caught_up == None
  assert pressed(store, held_bob, 0, 0, 100, 5)
    == insights.Stored(100, 5, 1100, insights.AsRequested)
  let assert Ok(Some(seen_by_alice)) = fx.view(store, held_alice)
  let assert Some(mark) = seen_by_alice.caught_up
  assert mark.seq == 60
  assert catalogue.close(store) == Ok(Nil)
}

// --- line marks -------------------------------------------------------------

fn put(
  store: Catalogue,
  held: fx.Who,
  generation: Int,
  lineage: Int,
  card: String,
  mark: insights.Mark,
  at: Int,
) -> insights.MarkResult {
  fx.mark(
    store,
    held,
    generation:,
    lineage:,
    change: insights.Put(card, mark),
    marked_at: at,
  )
}

pub fn a_mark_is_set_replaced_and_cleared_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("mark-basic"), 1, 180)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(2, 1, 100, 5))
    == insights.Written(1)

  assert put(store, held, 2, 1, "b1.r2", insights.Useful, 10)
    == insights.Marked(None)
  assert put(store, held, 2, 1, "b1.r2", insights.Wrong, 20)
    == insights.Marked(None)
  assert fx.marks(store, held)
    == Ok([insights.LineMark("b1.r2", 2, insights.Wrong, 20)])

  assert fx.mark(
      store,
      held,
      generation: 2,
      lineage: 1,
      change: insights.Clear("b1.r2"),
      marked_at: 30,
    )
    == insights.Cleared
  assert fx.marks(store, held) == Ok([])
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_clear_needs_no_card_but_still_needs_the_current_view_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("mark-clear"), 1, 190)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(2, 1, 100, 5))
    == insights.Written(1)

  // A card that was never marked, or that no view has any more, clears.
  assert fx.mark(
      store,
      held,
      generation: 2,
      lineage: 1,
      change: insights.Clear("gone"),
      marked_at: 1,
    )
    == insights.Cleared
  assert fx.mark(
      store,
      held,
      generation: 2,
      lineage: 0,
      change: insights.Clear("gone"),
      marked_at: 1,
    )
    == insights.Refused(insights.MarkStaleView)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_mark_needs_a_copy_the_current_view_and_a_card_id_of_one_to_sixty_four_bytes_test() {
  let assert #(store, [record, bare]) =
    fx.open_with_sessions(fx.path("mark-refusals"), 2, 200)
  let held = fx.held_by_owner(store, record.id)
  let held_bare = fx.held_by_owner(store, bare.id)
  assert insights.write_copy(store, record.id, fx.copy(2, 1, 100, 5))
    == insights.Written(1)

  assert put(store, held_bare, 0, 0, "c", insights.Noise, 1)
    == insights.Refused(insights.NoCopy)
  assert put(store, held, 1, 1, "c", insights.Noise, 1)
    == insights.Refused(insights.MarkStaleView)
  assert put(store, held, 2, 0, "c", insights.Noise, 1)
    == insights.Refused(insights.MarkStaleView)
  assert put(store, held, 2, 1, "", insights.Noise, 1)
    == insights.Refused(insights.BadMarkValue(insights.CardId))
  assert put(store, held, 2, 1, string.repeat("x", 65), insights.Noise, 1)
    == insights.Refused(insights.BadMarkValue(insights.CardId))
  assert put(store, held, 2, 1, string.repeat("x", 64), insights.Noise, 1)
    == insights.Marked(None)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn at_the_limit_a_new_card_replaces_the_oldest_mark_and_an_old_card_does_not_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("mark-limit"), 1, 210)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  // Card 0 is the oldest. Cards 1 and 2 share a time, so the card id breaks
  // that tie.
  let fill = fn(n) {
    let at = case n {
      0 -> 1
      _ -> 100 + n
    }
    let assert insights.Marked(None) =
      put(store, held, 0, 0, "c" <> pad(n), insights.Useful, at)
  }
  list.index_map(list.repeat(Nil, insights.marks_limit), fn(_, n) { fill(n) })
  let assert Ok(all) = fx.marks(store, held)
  assert list.length(all) == insights.marks_limit

  // Replacing a card that already has a mark never evicts.
  assert put(store, held, 0, 0, "c0005", insights.Wrong, 5000)
    == insights.Marked(None)

  // A new card does, and the oldest is the one that goes.
  assert put(store, held, 0, 0, "new", insights.Noise, 6000)
    == insights.Marked(Some("c0000"))
  let assert Ok(after) = fx.marks(store, held)
  assert list.length(after) == insights.marks_limit
  assert !list.any(after, fn(mark) { mark.card_id == "c0000" })
  assert list.any(after, fn(mark) { mark.card_id == "new" })
  assert catalogue.close(store) == Ok(Nil)
}

fn pad(n: Int) -> String {
  string.pad_start(int.to_string(n), 4, "0")
}

pub fn a_reader_sees_only_their_own_marks_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("mark-owners"), 1, 220)
  let alice = fx.principal(store, "alice")
  let bob = fx.principal(store, "bob")
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let held_alice = fx.held(store, alice, record.id)
  let held_bob = fx.held(store, bob, record.id)

  assert put(store, held_alice, 0, 0, "x", insights.Useful, 1)
    == insights.Marked(None)
  assert put(store, held_bob, 0, 0, "x", insights.Wrong, 2)
    == insights.Marked(None)
  assert fx.marks(store, held_alice)
    == Ok([insights.LineMark("x", 0, insights.Useful, 1)])
  assert fx.marks(store, held_bob)
    == Ok([insights.LineMark("x", 0, insights.Wrong, 2)])
  assert catalogue.close(store) == Ok(Nil)
}

// --- deleting, moving, importing --------------------------------------------

fn rows(store: Catalogue, session_id: String) -> #(Int, Int, Int) {
  #(
    count(store, "catalogue_insight_copies", session_id),
    count(store, "catalogue_insight_caught_up", session_id),
    count(store, "catalogue_insight_marks", session_id),
  )
}

fn count(store: Catalogue, table: String, session_id: String) -> Int {
  let assert Ok([n]) =
    catalogue.query(store, #(
      "SELECT COUNT(*) FROM " <> table <> " WHERE session_id = ?",
      [dev.ParamString(session_id)],
      decode.at([0], decode.int),
    ))
  n
}

// A session with a copy, a caught-up mark and a line mark for one reader.
fn populated(store: Catalogue, session_id: String) -> Nil {
  let held = fx.held_by_owner(store, session_id)
  let assert insights.Written(_) =
    insights.write_copy(store, session_id, fx.copy(0, 0, 100, 5))
  let assert insights.Stored(..) = pressed(store, held, 0, 0, 50, 2)
  let assert insights.Marked(None) =
    put(store, held, 0, 0, "b1.r1", insights.Useful, 1)
  assert rows(store, session_id) == #(1, 1, 1)
}

pub fn delete_insights_writes_the_stub_and_removes_every_readers_marks_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("erase-all"), 1, 240)
  let alice = fx.principal(store, "alice")
  populated(store, record.id)
  let held_alice = fx.held(store, alice, record.id)
  let assert insights.Stored(..) = pressed(store, held_alice, 0, 0, 10, 1)
  let assert insights.Marked(None) =
    put(store, held_alice, 0, 0, "b1.r9", insights.Noise, 3)

  assert insights.erase(store, record.id, insights.Stub(1, 0, 500))
    == insights.Erased(2)
  assert rows(store, record.id) == #(1, 0, 0)

  // A second call finds the same state and answers the same way.
  assert insights.erase(store, record.id, insights.Stub(1, 0, 600))
    == insights.Erased(3)
  assert rows(store, record.id) == #(1, 0, 0)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_superseded_delete_removes_no_mark_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("erase-late"), 1, 250)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(2, 0, 100, 5))
    == insights.Written(1)
  let assert insights.Stored(..) = pressed(store, held, 2, 0, 50, 2)
  let assert insights.Marked(None) =
    put(store, held, 2, 0, "b1.r1", insights.Useful, 1)

  // The copy is already past the generation this cleanup carries.
  assert insights.erase(store, record.id, insights.Stub(1, 0, 500))
    == insights.Superseded
  assert rows(store, record.id) == #(1, 1, 1)
  assert insights.erase(store, "no-such-session", insights.Stub(1, 0, 500))
    == insights.EraseNoSuchSession
  assert catalogue.close(store) == Ok(Nil)
}

/// What a reader holds from a read to continue it later: the whole view token.
fn token_of(read: insights.ViewRead) -> #(Int, Int, Int, String) {
  #(read.row.generation, read.row.lineage, read.row.revision, read.row.nonce)
}

/// The rule for a page of a read: it may continue only a view whose token is
/// the stored one in all four parts.
fn page_may_continue(
  held: #(Int, Int, Int, String),
  now: insights.ViewRead,
) -> Bool {
  held == token_of(now)
}

pub fn an_update_keeps_the_nonce_and_the_nonce_is_32_hex_digits_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-update"), 1, 410)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 1, 1))
    == insights.Written(1)
  let assert Ok(Some(first)) = fx.view(store, held)
  assert insights.write_copy(store, record.id, fx.copy(0, 1, 2, 1))
    == insights.Written(2)
  let assert Ok(Some(second)) = fx.view(store, held)

  assert first.row.nonce == second.row.nonce
  assert string.length(first.row.nonce) == 32
  assert string.lowercase(first.row.nonce) == first.row.nonce
  assert page_may_continue(token_of(first), first)
  assert !page_may_continue(token_of(first), second)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_move_away_and_back_gives_a_rebuilt_copy_a_token_no_old_page_can_continue_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-move"), 1, 420)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(before)) = fx.view(store, held)
  let old_token = token_of(before)

  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  let assert Ok(_) =
    catalogue.import_session(store, record.id, op: "move-2", from: "desk")

  // The daemon rebuilds the copy at the same point, so the three numbers are
  // what they were; only the nonce says it is another copy.
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(after)) = fx.view(store, held)
  let new_token = token_of(after)
  assert #(old_token.0, old_token.1, old_token.2)
    == #(new_token.0, new_token.1, new_token.2)
  assert old_token.3 != new_token.3
  assert !page_may_continue(old_token, after)
  assert page_may_continue(new_token, after)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_delete_and_a_reimport_of_the_same_id_give_a_new_token_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-delete"), 1, 430)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(before)) = fx.view(store, held)
  let old_token = token_of(before)

  assert catalogue.delete(store, record.id) == Ok(record)
  assert catalogue.reserve(store, record) == Ok(record)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(after)) = fx.view(store, held)

  assert #(old_token.0, old_token.1, old_token.2)
    == #(after.row.generation, after.row.lineage, after.row.revision)
  assert !page_may_continue(old_token, after)
  assert catalogue.close(store) == Ok(Nil)
}

// --- a press and a mark apply only to the row the view came from -----------

/// A press from a reader whose view carried `nonce`, for the copy's own point.
fn press_with_nonce(
  store: Catalogue,
  held: fx.Who,
  nonce: String,
  seq: Int,
  brief: Int,
) -> insights.PressResult {
  let sent =
    insights.Press(..fx.press_of(store, held, 0, 0, seq, brief), nonce:)
  let assert Ok([answer]) = insights.press(store, [sent])
  answer
}

/// A put of one card by a reader whose view carried `nonce`.
fn put_with_nonce(
  store: Catalogue,
  held: fx.Who,
  nonce: String,
  at: Int,
) -> insights.MarkResult {
  fx.mark_of_view(
    store,
    held,
    generation: 0,
    lineage: 0,
    nonce:,
    change: insights.Put("b1.r2", insights.Useful),
    marked_at: at,
  )
}

/// Both of a reader's answers for a view whose row is gone, and both for the
/// row that took its place, so each test below asks the same two questions.
fn assert_old_view_is_refused_and_new_one_is_not(
  store: Catalogue,
  held: fx.Who,
  old_nonce: String,
) -> Nil {
  let assert Ok(Some(now)) = fx.view(store, held)
  assert press_with_nonce(store, held, old_nonce, 50, 2)
    == insights.Skipped(insights.StaleView)
  assert put_with_nonce(store, held, old_nonce, 10)
    == insights.Refused(insights.MarkStaleView)
  assert fx.marks(store, held) == Ok([])
  assert press_with_nonce(store, held, now.row.nonce, 50, 2)
    == insights.Stored(50, 2, 1050, insights.AsRequested)
  assert put_with_nonce(store, held, now.row.nonce, 10) == insights.Marked(None)
}

pub fn a_delete_and_a_reimport_of_the_same_id_refuse_a_press_and_a_mark_of_the_old_view_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-press-delete"), 1, 440)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(before)) = fx.view(store, held)

  assert catalogue.delete(store, record.id) == Ok(record)
  assert catalogue.reserve(store, record) == Ok(record)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  // Same id, generation, lineage and revision; only the nonce differs.
  assert_old_view_is_refused_and_new_one_is_not(store, held, before.row.nonce)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_move_away_and_back_refuse_a_press_and_a_mark_of_the_old_view_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-press-move"), 1, 450)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(before)) = fx.view(store, held)

  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  let assert Ok(_) =
    catalogue.import_session(store, record.id, op: "move-2", from: "desk")
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)

  assert_old_view_is_refused_and_new_one_is_not(store, held, before.row.nonce)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_older_revision_of_the_same_row_is_still_accepted_by_a_press_and_a_mark_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-press-older"), 1, 460)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(first)) = fx.view(store, held)

  // Two more writes at the same point: the reader's view is revision 1 and the
  // row is at revision 3, with the same nonce.
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(2)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(3)
  assert first.row.revision == 1

  assert press_with_nonce(store, held, first.row.nonce, 50, 2)
    == insights.Stored(50, 2, 1050, insights.AsRequested)
  assert put_with_nonce(store, held, first.row.nonce, 10)
    == insights.Marked(None)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_nonce_not_32_lower_case_hex_digits_is_named_and_stores_nothing_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("nonce-malformed"), 1, 470)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let assert Ok(Some(before)) = fx.view(store, held)
  let good = before.row.nonce

  let bad = [
    "",
    string.slice(good, 0, 31),
    good <> "0",
    string.slice(good, 0, 31) <> "g",
    string.slice(good, 0, 31) <> " ",
    string.slice(good, 0, 31) <> "é",
  ]

  // Upper-case hex digits are malformed too; this one has letters in it.
  let upper = "ABCDEF0123456789ABCDEF0123456789"
  list.each([upper, ..bad], fn(nonce) {
    assert press_with_nonce(store, held, nonce, 50, 2)
      == insights.Skipped(insights.BadPressValue(insights.Nonce))
    assert put_with_nonce(store, held, nonce, 10)
      == insights.Refused(insights.BadMarkValue(insights.Nonce))
  })

  assert fx.view(store, held) == Ok(Some(before))
  assert fx.marks(store, held) == Ok([])
  assert catalogue.close(store) == Ok(Nil)
}

// --- numbers SQLite cannot hold ---------------------------------------------

/// The first integer above SQLite's 64-bit range and the first one below it.
const beyond_int64 = [9_223_372_036_854_775_808, -9_223_372_036_854_775_809]

pub fn a_press_with_an_integer_beyond_64_bits_is_refused_and_stores_nothing_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("int64-press"), 1, 480)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert pressed(store, held, 0, 0, 80, 4)
    == insights.Stored(80, 4, 1080, insights.AsRequested)
  let assert Ok(Some(before)) = fx.view(store, held)
  let base = fx.press_of(store, held, 0, 0, 90, 5)

  list.each(beyond_int64, fn(n) {
    let cases = [
      #(insights.Press(..base, generation: n), insights.Generation),
      #(insights.Press(..base, lineage: n), insights.Lineage),
      #(insights.Press(..base, seq: n), insights.Seq),
      #(insights.Press(..base, brief: n), insights.Brief),
      #(insights.Press(..base, at: n), insights.Time),
      #(insights.Press(..base, pressed_at: n), insights.Time),
    ]
    list.each(cases, fn(one) {
      assert insights.press(store, [one.0])
        == Ok([insights.Skipped(insights.BadPressValue(one.1))])
      assert fx.view(store, held) == Ok(Some(before))
    })
  })
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_mark_with_an_integer_beyond_64_bits_is_refused_and_changes_nothing_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("int64-mark"), 1, 490)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert put(store, held, 0, 0, "b1.r2", insights.Useful, 10)
    == insights.Marked(None)
  let nonce = fx.nonce_of(store, held)
  let change = insights.Put("b1.r2", insights.Wrong)
  let marks_before = fx.marks(store, held)

  list.each(beyond_int64, fn(n) {
    let cases = [
      #(#(n, 0, 20), insights.Generation),
      #(#(0, n, 20), insights.Lineage),
      #(#(0, 0, n), insights.Time),
    ]
    list.each(cases, fn(one) {
      let #(#(generation, lineage, marked_at), field) = one
      assert fx.mark_of_view(
          store,
          held,
          generation:,
          lineage:,
          nonce:,
          change:,
          marked_at:,
        )
        == insights.Refused(insights.BadMarkValue(field))
      assert fx.marks(store, held) == marks_before
    })
  })
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_erase_with_an_integer_beyond_64_bits_is_refused_and_removes_nothing_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("int64-erase"), 1, 500)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  assert put(store, held, 0, 0, "b1.r2", insights.Useful, 10)
    == insights.Marked(None)
  let assert Ok(Some(before)) = fx.view(store, held)
  let marks_before = fx.marks(store, held)

  list.each(beyond_int64, fn(n) {
    let cases = [
      #(insights.Stub(n, 0, 500), insights.Generation),
      #(insights.Stub(1, n, 500), insights.Lineage),
      #(insights.Stub(1, 0, n), insights.Time),
    ]
    list.each(cases, fn(one) {
      assert insights.erase(store, record.id, one.0)
        == insights.EraseInvalid(one.1)
      assert fx.view(store, held) == Ok(Some(before))
      assert fx.marks(store, held) == marks_before
    })
  })
  assert catalogue.close(store) == Ok(Nil)
}

pub fn deleting_a_session_removes_every_insights_row_and_nothing_blocks_it_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("delete-session"), 1, 260)
  populated(store, record.id)

  // Foreign keys are on: a missed delete would fail the removal.
  assert catalogue.delete(store, record.id) == Ok(record)
  assert rows(store, record.id) == #(0, 0, 0)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_reused_session_id_inherits_no_copy_no_place_and_no_mark_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("delete-reuse"), 1, 270)
  populated(store, record.id)
  assert catalogue.delete(store, record.id) == Ok(record)

  assert catalogue.reserve(store, record) == Ok(record)
  let held = fx.held_by_owner(store, record.id)
  assert fx.view(store, held) == Ok(None)
  assert fx.marks(store, held) == Ok([])
  assert pressed(store, held, 0, 0, 1, 1) == insights.Skipped(insights.Unknown)

  // A late copy write for the deleted session, sent before the delete, is
  // simply a first write for the new one: nothing of the old session is read.
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 3, 1))
    == insights.Written(1)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn finishing_a_move_removes_the_copy_and_the_marks_on_the_source_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("move-finish"), 1, 280)
  populated(store, record.id)

  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")

  // While the move is under way nothing is removed.
  assert rows(store, record.id) == #(1, 1, 1)
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  assert rows(store, record.id) == #(0, 0, 0)

  // A repeat of the finished move changes nothing.
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  assert rows(store, record.id) == #(0, 0, 0)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_failed_move_keeps_the_copy_and_the_marks_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("move-abort"), 1, 290)
  populated(store, record.id)

  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.abort_move(store, record.id, op: "move-1")
  assert rows(store, record.id) == #(1, 1, 1)

  // A finish that names another op is refused and removes nothing.
  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-2", to: "desk")
  assert catalogue.finish_move(store, record.id, op: "move-1")
    == Error(catalogue.Conflict)
  assert rows(store, record.id) == #(1, 1, 1)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_import_clears_leftovers_and_a_repeated_import_keeps_what_was_rebuilt_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("move-import"), 1, 300)
  populated(store, record.id)
  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")

  // A copy write that was queued before the move finished is refused, so no
  // row appears for a session this catalogue gave away.
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 9, 1))
    == insights.MovedAway
  assert insights.erase(store, record.id, insights.Stub(1, 0, 5))
    == insights.EraseMovedAway
  assert rows(store, record.id) == #(0, 0, 0)

  // A leftover that got in some other way, here by writing the row directly,
  // does not come back with the session either.
  let planted =
    sql.set_insight_copy(
      record.id,
      0,
      0,
      "current",
      None,
      None,
      None,
      None,
      0,
      0,
      None,
      0,
      "",
      "",
    )
  let assert Ok(_) =
    catalogue.query(store, #(planted.0, planted.1, decode.success(Nil)))
  assert rows(store, record.id) == #(1, 0, 0)

  // The session comes back under a new op: nothing of the old copy returns.
  let assert Ok(_) =
    catalogue.import_session(store, record.id, op: "move-2", from: "desk")
  assert rows(store, record.id) == #(0, 0, 0)

  // The daemon rebuilds the copy; the same import arriving again must not
  // remove it.
  assert insights.write_copy(store, record.id, fx.copy(1, 0, 20, 2))
    == insights.Written(1)
  let assert Ok(_) =
    catalogue.import_session(store, record.id, op: "move-2", from: "desk")
  assert rows(store, record.id) == #(1, 0, 0)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_session_first_imported_here_starts_with_no_rows_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("move-first"), 1, 310)
  let assert Ok(_) =
    catalogue.import_session(store, record.id, op: "move-1", from: "desk")
  assert rows(store, record.id) == #(0, 0, 0)
  assert catalogue.close(store) == Ok(Nil)
}

// --- reads and their plans --------------------------------------------------

pub fn heads_read_columns_in_order_leave_out_missing_copies_and_stop_at_twenty_four_test() {
  let #(store, records) = fx.open_with_sessions(fx.path("heads"), 25, 320)
  let owner = fx.owner(store)
  let helds = list.map(records, fn(record) { fx.held(store, owner, record.id) })

  // Every second session has a copy.
  list.index_map(records, fn(record, index) {
    case index % 2 {
      0 -> {
        let assert insights.Written(_) =
          insights.write_copy(store, record.id, fx.copy(0, 0, index + 1, 1))
        Nil
      }
      _ -> Nil
    }
  })
  let assert Ok(first_24) = fx.heads(store, list.take(helds, 24))
  assert list.map(first_24, fn(head) { head.session_id })
    == list.index_map(list.take(records, 24), fn(record, index) {
      #(record.id, index)
    })
    |> list.filter(fn(pair) { pair.1 % 2 == 0 })
    |> list.map(fn(pair) { pair.0 })
  assert list.all(first_24, fn(head) { head.cards != "" })
  assert fx.heads(store, helds) == Error(insights.TooManySessions(24))
  assert fx.heads(store, []) == Ok([])
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_head_carries_this_readers_mark_only_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("heads-mark"), 1, 350)
  let alice = fx.principal(store, "alice")
  let bob = fx.principal(store, "bob")
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 100, 5))
    == insights.Written(1)
  let held_alice = fx.held(store, alice, record.id)
  let held_bob = fx.held(store, bob, record.id)
  let assert insights.Stored(..) = pressed(store, held_alice, 0, 0, 70, 3)

  let assert Ok([for_alice]) = fx.heads(store, [held_alice])
  let assert Ok([for_bob]) = fx.heads(store, [held_bob])
  assert option.map(for_alice.caught_up, fn(mark) { mark.seq }) == Some(70)
  assert for_bob.caught_up == None
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_stored_status_the_build_does_not_know_fails_the_read_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("status-unknown"), 1, 370)
  let held = fx.held_by_owner(store, record.id)
  assert insights.write_copy(store, record.id, fx.copy(0, 0, 1, 1))
    == insights.Written(1)

  // The table's own check forbids an unknown status, so a file that holds one
  // was edited. Dropping the check is how the test makes one.
  let assert Ok(_) =
    catalogue.query(store, #(
      "PRAGMA ignore_check_constraints = 1",
      [],
      decode.success(Nil),
    ))
  let assert Ok(_) =
    catalogue.query(store, #(
      "UPDATE catalogue_insight_copies SET status = 'done'",
      [],
      decode.success(Nil),
    ))
  let assert Error(insights.ReadFailed(_)) = fx.view(store, held)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn status_words_round_trip_test() {
  let all = [
    insights.Current,
    insights.Behind,
    insights.Working,
    insights.Off,
    insights.NoRoute,
    insights.Consent,
    insights.Budget,
    insights.Limit,
    insights.Failed,
    insights.TooLarge,
    insights.NotRead,
  ]
  assert list.map(all, fn(status) {
      insights.status_from_text(insights.status_text(status))
    })
    == list.map(all, Ok)
  assert insights.status_from_text("done") == Error(Nil)
}

fn plan(
  store: Catalogue,
  generated: #(String, List(dev.Param), decode.Decoder(a)),
) -> List(String) {
  let assert Ok(lines) =
    catalogue.query(store, #(
      "EXPLAIN QUERY PLAN " <> generated.0,
      generated.1,
      decode.at([3], decode.string),
    ))
  lines
}

fn plan_exec(
  store: Catalogue,
  generated: #(String, List(dev.Param)),
) -> List(String) {
  plan(store, #(generated.0, generated.1, decode.success(Nil)))
}

pub fn every_keyed_read_searches_by_key_and_none_scans_a_table_test() {
  let #(store, _) = fx.open_with_sessions(fx.path("plans"), 1, 380)
  let plans = [
    plan(store, sql.insight_copy_columns("s")),
    plan(store, sql.insight_copy_cards("s")),
    plan(store, sql.insight_copy_press("s")),
    plan(store, sql.insight_copy_view("s")),
    plan(store, sql.insight_caught_up_for("s", "p")),
    plan(store, sql.insight_marks_for("s", "p", insights.marks_limit)),
    plan(store, sql.insight_mark_count("s", "p")),
    plan(store, sql.insight_oldest_mark("s", "p")),
    plan(store, sql.insight_mark_of("s", "p", "c")),
  ]
  list.each(plans, fn(lines) {
    assert list.any(lines, fn(line) { string.contains(line, "SEARCH") })
    assert !list.any(lines, fn(line) {
      string.starts_with(line, "SCAN") && !string.contains(line, "CONSTANT")
    })
  })
  assert catalogue.close(store) == Ok(Nil)
}

pub fn the_deletes_are_keyed_too_test() {
  let #(store, _) = fx.open_with_sessions(fx.path("plans-writes"), 1, 390)
  let plans = [
    plan_exec(store, sql.delete_insight_marks("s")),
    plan_exec(store, sql.delete_insight_caught_up("s")),
    plan_exec(store, sql.delete_insight_copy("s")),
    plan_exec(store, sql.delete_insight_mark("s", "p", "c")),
  ]
  list.each(plans, fn(lines) {
    assert list.any(lines, fn(line) { string.contains(line, "SEARCH") })
    assert !list.any(lines, fn(line) { string.starts_with(line, "SCAN") })
  })
  assert catalogue.close(store) == Ok(Nil)
}
