//// Tests for `client/session_insight/control` and `/store`: the control cell's
//// wire form, and the commits of protocol-change/135 sections 1 and 2 against
//// a real session store, through the runtime's reserved-fact writer.
//// Everything here is made up, and nothing sends anything.

import client/insight_recipient.{type Recipient}
import client/session_insight/control
import client/session_insight/store
import core/clock
import core/ids
import core/json
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import runtime/api
import session_view/insight/brief
import session_view/insight/codec
import session_view/insight/fact
import session_view/insight/progress
import support/insight_rig as rig

fn recipient() -> Recipient {
  let assert Ok(found) =
    insight_recipient.of_json(
      json.Object([
        #("dialect", json.String("openai")),
        #("scheme", json.String("https")),
        #("host", json.String("fixture.invalid")),
        #("port", json.Int(443)),
        #("path", json.String("/v1")),
        #("key_name", json.String("FIXTURE_KEY")),
        #("profile", json.Null),
      ]),
    )
    as "the fixture recipient reads"
  found
}

fn approved() -> control.Switch {
  control.Approved(recipient: recipient(), custody: "")
}

pub fn a_control_cell_reads_back_as_written_test() {
  let on =
    control.Control(
      switch: approved(),
      generation: 3,
      lineage: 5,
      leaf: "an-entry",
    )
  list.each(
    [on, control.new(""), control.Control(..on, switch: control.Off)],
    fn(cell) {
      let assert Ok(value) = control.encode(cell) as "the cell encodes"
      assert control.decode(value) == Ok(cell)
    },
  )
}

pub fn a_damaged_control_cell_is_refused_test() {
  let assert Ok(json.Object(fields)) =
    control.encode(control.Control(..control.new(""), switch: approved()))
    as "an on cell is an object"

  // Every member is required, an on switch needs its recipient, and an unknown
  // version and an unknown switch word are refused.
  list.each(fields, fn(field) {
    let without = list.filter(fields, fn(other) { other.0 != field.0 })
    assert control.decode(json.Object(without)) == Error(control.Unreadable)
  })
  list.each(
    [
      #("recipient", json.Null),
      #("v", json.Int(2)),
      #("switch", json.String("maybe")),
      #("generation", json.Int(-1)),
    ],
    fn(change) {
      let changed = list.key_set(fields, change.0, change.1)
      assert control.decode(json.Object(changed)) == Error(control.Unreadable)
    },
  )
}

pub fn turning_on_creates_the_cells_once_and_off_keeps_them_test() {
  let r = rig.open()
  let assert Ok(empty) = store.cells(r.session) as "an empty session reads"
  assert empty.control == None
  assert store.switched_off(empty.control) == Ok([])

  let assert Ok(edits) = store.switched_on(empty, approved(), "e1")
    as "the enable commit is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), edits) as "it commits"
  let assert Ok(on) = store.cells(r.session) as "the cells read back"
  let assert Some(store.At(cell, _)) = on.control as "the control cell"
  assert cell.switch == approved()
  assert cell.leaf == "e1"
  assert on.spend != None
  assert option.map(on.progress, fn(at) { at.value }) == Some(progress.start())

  // Off keeps the state and spend and bumps nothing.
  let assert Ok(off_edits) = store.switched_off(on.control) as "off is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), off_edits) as "off commits"
  let assert Ok(off) = store.cells(r.session) as "read after off"
  assert option.map(off.control, fn(at) { at.value.switch })
    == Some(control.Off)
  assert off.progress == on.progress
  assert off.spend == on.spend

  // A stale control write loses and changes nothing.
  let assert Ok(stale) = store.switched_on(on, approved(), "e1")
    as "a write from the earlier read"
  assert store.commit(rig.writer(r), stale) == Error(store.Moved)
  rig.close(r)
}

pub fn a_part_is_stored_whole_and_never_twice_test() {
  let r = rig.open()
  let held = turned_on(r)
  let assert Some(state) = held.progress as "the state"
  let facts = many_facts(90)
  let assert Ok(next) = progress.add_end(state.value, progress.End("e9", 9, 90))
    as "an end is added"
  let assert Ok(edits) = store.part(facts, [], next, state.seq)
    as "the part commit is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), edits) as "the part commits"

  // Ninety facts are read in more than one page, in number order.
  let assert Ok(read) = store.cells(r.session) as "the cells read"
  assert list.map(read.facts, fn(one) { one.n })
    == list.map(facts, fn(one) { one.n })
  assert option.map(read.progress, fn(at) { at.value }) == Some(next)

  // The same part again meets a moved state, so neither the facts nor the end
  // are written twice.
  let again = store.commit(rig.writer(r), edits)
  assert again == Error(store.Moved)
  let assert Ok(after) = store.cells(r.session) as "the cells read again"
  assert after == read
  rig.close(r)
}

pub fn a_brief_expects_what_it_was_built_from_test() {
  let r = rig.open()
  let held = turned_on(r)
  let assert Some(state) = held.progress as "the state"
  let written = a_brief(1)
  let counted = progress.with_brief(state.value)
  let assert Ok(edits) = store.briefed(written, None, counted, state.seq)
    as "the brief commit is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), edits) as "it commits"
  assert store.commit(rig.writer(r), edits) == Error(store.Moved)
  let assert Ok(read) = store.cells(r.session) as "the cells read"
  assert option.map(read.brief, fn(at) { at.value }) == Some(written)
  rig.close(r)
}

pub fn a_damaged_cell_fails_the_whole_read_test() {
  let r = rig.open()
  let _held = turned_on(r)

  // A fact stored under another fact's key is damage, not a different fact.
  let assert Ok(Nil) =
    api.put_reserved_fact(
      r.runtime,
      codec.fact_key(2),
      codec.fact_to_json(a_fact(1)),
    )
    as "a mismatched cell is written"
  assert store.cells(r.session) == Error(store.Damaged(codec.fact_key(2)))
  rig.close(r)
}

fn turned_on(r: rig.Rig) -> store.Cells {
  let assert Ok(empty) = store.cells(r.session) as "an empty session reads"
  let assert Ok(edits) = store.switched_on(empty, approved(), "")
    as "enable is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), edits) as "enable commits"
  let assert Ok(held) = store.cells(r.session) as "the cells read"
  held
}

fn many_facts(count: Int) -> List(fact.Fact) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) { a_fact(index + 1) })
}

fn a_fact(n: Int) -> fact.Fact {
  let #(id, _) = ids.mint_entry(ids.generator(clock.fixed(at: n), seed: n))
  fact.Fact(
    n:,
    kind: fact.Decision,
    says: fact.Says("made-up decision " <> int.to_string(n), None),
    basis: fact.FromClaim,
    cites: [ids.entry_id_to_string(id)],
    quote: "made-up quote",
    links: [],
    at: n,
  )
}

fn a_brief(number: Int) -> brief.Brief {
  brief.Brief(
    at: 100,
    through: 0,
    where: [],
    decisions: [],
    results: [],
    open: [],
    changes: [],
    covers: None,
    number:,
    model: "fixture-model",
    since: [],
  )
}
