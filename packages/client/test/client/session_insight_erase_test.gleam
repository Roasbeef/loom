//// "Delete insights" over a real session store (protocol-change/135, section
//// 4), and the records behind a card (section 7). The store is real, every
//// name is made up, and nothing is sent to a model.

import client/insight_recipient
import client/session_insight/control
import client/session_insight/erase
import client/session_insight/host
import client/session_insight/projection
import client/session_insight/sources
import client/session_insight/store
import core/ids
import core/json
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import runtime/api
import session_view/insight/brief
import session_view/insight/fact
import session_view/insight/progress
import session_view/insight/reply
import storage/insights
import support/insight_rig as rig
import support/insight_routes as routes

fn approved() -> control.Switch {
  let assert Ok(recipient) =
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
  control.Approved(recipient:, custody: "")
}

fn entry(n: Int) -> String {
  ids.entry_id_to_string(rig.entry_id(n))
}

fn a_fact(n: Int, cites: List(Int)) -> fact.Fact {
  fact.Fact(
    n:,
    kind: fact.Decision,
    says: fact.Says("made-up decision " <> int.to_string(n), None),
    basis: fact.FromClaim,
    cites: list.map(cites, entry),
    quote: "made-up quote",
    links: [],
    at: n,
  )
}

fn a_claim(n: Int, message: Int, accepts: Int) -> fact.Claim {
  fact.Claim(
    n:,
    act: fact.Approved,
    text: "approved it",
    principal: "principal-alice",
    name: "Alice",
    message: entry(message),
    quote: "go ahead",
    accepts: Some(fact.Accepts(entry: entry(accepts), quote: "I will")),
    at: n,
  )
}

/// A session with a transcript and insights stored for it.
fn stored() -> rig.Rig {
  let r = rig.open()
  rig.say(r, 1, [
    rig.Agent("I will do the work."),
    rig.Person("principal-alice", "Alice", "go ahead"),
    rig.Agent("Done."),
  ])
  let assert Ok(empty) = store.cells(r.session) as "an empty session reads"
  let assert Ok(on) = store.switched_on(empty, approved(), entry(3))
    as "enable is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), on) as "enable commits"
  let assert Ok(held) = store.cells(r.session) as "the cells read"
  let assert Some(state) = held.progress as "the state"
  let assert Ok(next) =
    progress.add_end(state.value, progress.End(entry(3), 3, 3))
    as "an end is added"
  let assert Ok(part) =
    store.part(
      [a_fact(1, [1, 2]), a_fact(2, [3])],
      [a_claim(1, 2, 1)],
      next,
      state.seq,
    )
    as "the part is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), part) as "the part commits"

  // A brief is stored as well, so a deletion has one to remove.
  let assert Ok(after_part) = store.cells(r.session) as "the cells read again"
  let assert Some(state_now) = after_part.progress as "the state again"
  let assert Ok(brief_edits) =
    store.briefed(
      brief.Brief(
        at: 100,
        through: 3,
        where: [],
        decisions: [],
        results: [],
        open: [],
        changes: [],
        covers: None,
        number: 1,
        model: "fixture-model",
        since: [],
      ),
      None,
      progress.with_brief(state_now.value),
      state_now.seq,
    )
    as "the brief is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), brief_edits)
    as "the brief commits"
  r
}

fn deps(r: rig.Rig) -> erase.Deps {
  erase.Deps(session: r.session, writer: rig.writer(r))
}

pub fn deleting_removes_the_cells_and_raises_the_generation_test() {
  let r = stored()
  let assert Ok(before) = store.cells(r.session) as "cells before"
  let assert Some(store.At(was, _)) = before.control as "a control cell"
  assert list.length(before.facts) == 2
  assert before.brief != None
  let spend = before.spend

  assert erase.apply(deps(r))
    == Ok(erase.Erased(generation: was.generation + 1, lineage: was.lineage))

  let assert Ok(after) = store.cells(r.session) as "cells after"
  assert after.facts == []
  assert after.claims == []
  assert after.progress == None
  assert after.brief == None

  // The switch is off, the generation is the next, and the spend is kept.
  let assert Some(store.At(now, _)) = after.control as "still a control cell"
  assert now.switch == control.Off
  assert now.generation == was.generation + 1
  assert after.spend == spend

  // The transcript is not touched.
  assert rig.leaf(r) == Some(rig.entry_id(3))
  rig.close(r)
}

/// `arrival.disarm` removes a control cell it cannot read and keeps the cells
/// stored under it, so a later switch-on would read the old facts again.
pub fn cells_left_without_a_control_cell_are_still_deleted_test() {
  let r = stored()
  let assert Ok(held) = store.cells(r.session) as "cells before"
  let assert Some(store.At(_, seq)) = held.control as "a control cell"
  let assert Ok(Nil) =
    rig.writer(r)([api.ReservedFactRemove(key: control.key, expected: seq)])
    as "the control cell is removed"

  assert erase.apply(deps(r)) == Ok(erase.Cleared)
  let assert Ok(after) = store.cells(r.session) as "cells after"
  assert after.facts == []
  assert after.claims == []
  assert after.progress == None
  assert after.brief == None
  assert after.control == None
  rig.close(r)
}

pub fn a_control_cell_that_does_not_read_is_deleted_with_the_rest_test() {
  let r = stored()
  let assert Ok(Nil) =
    api.put_reserved_fact(r.runtime, control.key, json.String("not a control"))
    as "the control cell is damaged"
  let assert Error(store.Damaged(_)) = store.cells(r.session)

  assert erase.apply(deps(r)) == Ok(erase.Cleared)
  let assert Ok(after) = store.cells(r.session) as "cells after"
  assert after.facts == []
  assert after.control == None
  rig.close(r)
}

pub fn a_deletion_that_loses_every_race_is_contended_not_busy_test() {
  let r = stored()
  let lost =
    erase.Deps(session: r.session, writer: fn(_) { Error(api.RaceLost) })
  assert erase.apply(lost) == Error(erase.Contended)

  let failing =
    erase.Deps(session: r.session, writer: fn(_) {
      Error(api.RuntimeUnavailable)
    })
  assert erase.apply(failing) == Error(erase.Busy)
  rig.close(r)
}

pub fn deleting_twice_answers_the_same_and_raises_again_test() {
  let r = stored()
  let assert Ok(erase.Erased(first, _)) = erase.apply(deps(r))
  assert erase.apply(deps(r)) == Ok(erase.Erased(first + 1, 0))
  rig.close(r)
}

pub fn a_session_never_switched_on_has_nothing_to_delete_test() {
  let r = rig.open()
  assert erase.apply(deps(r)) == Ok(erase.NothingStored)
  let assert Ok(cells) = store.cells(r.session) as "the cells read"
  assert cells.control == None
  rig.close(r)
}

pub fn a_damaged_fact_can_still_be_deleted_test() {
  let r = stored()

  // A fact stored under another fact's key is damage and fails every read.
  let assert Ok(Nil) =
    api.put_reserved_fact(
      r.runtime,
      "insight/fact/00000099",
      json.String("not a fact"),
    )
    as "a damaged cell is written"
  let assert Error(store.Damaged(_)) = store.cells(r.session)

  let assert Ok(erase.Erased(..)) = erase.apply(deps(r))
  let assert Ok(after) = store.cells(r.session) as "the cells read again"
  assert after.facts == []
  rig.close(r)
}

fn reading(r: rig.Rig, secrets: List(String)) -> sources.Deps {
  sources.Deps(
    session: r.session,
    asks: fn() { Ok([]) },
    home: None,
    secrets: fn() { secrets },
    host: routes.daemon(process.new_subject()),
  )
}

fn texts(found: List(reply.Record)) -> List(#(String, reply.Role)) {
  list.map(found, fn(one) { #(one.text, one.by) })
}

pub fn a_fact_shows_the_records_it_cites_test() {
  let r = stored()
  let assert Ok(found) = sources.read(reading(r, []), "f1")
  assert list.map(found, fn(one) { one.entry }) == [entry(1), entry(2)]
  assert texts(found)
    == [
      #("I will do the work.", reply.AgentRole),
      #("go ahead", reply.PersonRole),
    ]
  let assert [_, person] = found
  assert person.name == Some("Alice")
  rig.close(r)
}

pub fn a_claim_shows_its_message_and_the_message_it_accepts_test() {
  let r = stored()
  let assert Ok(found) = sources.read(reading(r, []), "c1")
  assert list.map(found, fn(one) { one.entry }) == [entry(2), entry(1)]
  rig.close(r)
}

pub fn a_line_shows_the_records_of_its_facts_test() {
  let r = stored()
  let assert Ok(held) = store.cells(r.session) as "the cells read"
  let assert Some(state) = held.progress as "the state"
  let written =
    brief.Brief(
      at: 777,
      through: 2,
      where: [brief.Line("the work is done", [2], [])],
      decisions: [],
      results: [],
      open: [],
      changes: [],
      covers: None,
      number: 2,
      model: "fixture-model",
      since: [#(2, 2)],
    )
  let assert Ok(edits) =
    store.briefed(
      written,
      option.map(held.brief, fn(at) { at.seq }),
      progress.with_brief(state.value),
      state.seq,
    )
    as "the brief is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), edits) as "it commits"

  let assert Ok(found) = sources.read(reading(r, []), "b777.w1")
  assert list.map(found, fn(one) { one.entry }) == [entry(3)]
  rig.close(r)
}

pub fn an_id_the_session_does_not_hold_is_not_found_test() {
  let r = stored()
  list.each(["f9", "c9", "a:ask-0123456789", "b1.w1", "g5"], fn(id) {
    assert sources.read(reading(r, []), id) == Error(sources.NotFound)
  })
  rig.close(r)
}

pub fn a_record_off_the_branch_is_gone_test() {
  let r = stored()

  // A rewind to the first entry leaves fact 2's record off the branch.
  rig.navigate(r, Some(rig.entry_id(1)))
  assert sources.read(reading(r, []), "f2") == Error(sources.NotFound)
  let assert Ok(_) = sources.read(reading(r, []), "f1")
  rig.close(r)
}

pub fn the_mask_of_this_moment_hides_a_secret_added_later_test() {
  let r = rig.open()
  rig.say(r, 1, [
    rig.Person("principal-alice", "Alice", "use hunter2-the-long-value please"),
  ])
  let assert Ok(empty) = store.cells(r.session) as "an empty session"
  let assert Ok(on) = store.switched_on(empty, approved(), entry(1))
    as "enable is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), on) as "enable commits"
  let assert Ok(held) = store.cells(r.session) as "the cells read"
  let assert Some(state) = held.progress as "the state"
  let assert Ok(part) = store.part([a_fact(1, [1])], [], state.value, state.seq)
    as "the part is built"
  let assert Ok(Nil) = store.commit(rig.writer(r), part) as "it commits"

  let assert Ok([shown]) =
    sources.read(reading(r, ["hunter2-the-long-value"]), "f1")
  assert shown.text == "use [secret] please"
  rig.close(r)
}

pub fn a_host_that_cannot_name_senders_is_unreadable_test() {
  let r = stored()
  let broken =
    sources.Deps(
      ..reading(r, []),
      host: host.Host(..routes.daemon(process.new_subject()), senders: fn(_) {
        Error(Nil)
      }),
    )
  assert sources.read(broken, "f1") == Error(sources.Unreadable)
  rig.close(r)
}

// --- the copy after a deletion -----------------------------------------------

fn a_sent_copy(generation: Int) -> insights.Copy {
  insights.Copy(
    generation:,
    lineage: 2,
    status: insights.Current,
    covers: None,
    newer_records: 0,
    records_at: 5,
    model: Some("model-a"),
    written_at: 5,
    cards: "cards",
    view: "view",
  )
}

pub fn a_copy_of_an_earlier_generation_is_not_brought_back_test() {
  let cell =
    control.Control(switch: control.Off, generation: 4, lineage: 2, leaf: "")

  // The machine's last copy is of the generation before the delete, so the
  // off copy has no cards, and one of the same generation keeps them.
  let gone = projection.off(cell, Some(a_sent_copy(3)), 9)
  assert gone.cards == ""
  assert gone.view == ""
  assert gone.generation == 4
  assert gone.status == insights.Off

  let kept = projection.off(cell, Some(a_sent_copy(4)), 9)
  assert kept.cards == "cards"
  assert kept.status == insights.Off
}
