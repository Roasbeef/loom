//// The registry's calls about a session's insights (protocol-change/135, A3).
////
//// The registry owns the catalogue connection once it has started, so a test
//// cannot write a copy beside it: every copy here is written through
//// `manager.write_insight_copy`, which is also the call the machine will use.
//// That write is a cast handled in the registry's turn, so the next call from
//// the same process queues behind it, and a test needs no wait.
////
//// The first two tests walk the calls by example. The third states the mark
//// rules as a model and runs generated command sequences against a real
//// registry with `statem`: a reader has at most one mark on a card, a put
//// replaces and a clear removes it, and after a rewind (which raises the
//// lineage) a mark made against the old view is refused and changes nothing.

import client/daemon/domain as domain_service
import client/daemon/manager
import client/session_insight/host as insight_host
import core/clock
import core/ids
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck
import session_view/insight/record as insight_record
import statem
import storage/access
import storage/catalogue
import storage/insights
import telemetry/field
import telemetry/level

const alice = "alice"

const bob = "bob"

/// A view nonce that is not the stored one: 32 lower-case hex digits.
const other_nonce = "ffffffffffffffffffffffffffffffff"

// --- fixtures ---------------------------------------------------------------

fn registration(seed: Int) -> catalogue.Registration {
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed:)
  let #(id, _) = ids.mint_session(generator)
  let id = ids.session_id_to_string(id)
  catalogue.Registration(
    id:,
    path: "/unopened-insights-test/" <> id <> ".db",
    workspace: "/workspace/project",
    name: "session " <> int.to_string(seed),
    configuration: "",
    created_at: 1_700_000_000_000,
    request_key: "request-" <> int.to_string(seed),
    state: catalogue.Reserved,
    profile: None,
    model: None,
    executor: "",
    pool: "",
    subtitle: None,
  )
}

fn saved(store: catalogue.Catalogue, seed: Int) -> catalogue.Registration {
  let record = registration(seed)
  assert catalogue.reserve(store, record) == Ok(record)
  let assert Ok(record) = catalogue.confirm(store, record.id)
    as "the fixture is initialized metadata and is never opened"
  record
}

fn start(store: catalogue.Catalogue) -> manager.Manager(String) {
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, _owner, _directory) {
          Ok(record.id)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "daemon-insights-test",
      limit: 1,
    )
    as "the registry starts without opening any session"
  registry
}

/// Creates a reader that the catalogue knows, under the id the calls name.
/// Marks and caught-up marks refer to the reader's principal row, so a reader
/// who was never created cannot press or mark. The digest is a made-up value
/// that differs by reader.
fn reader(store: catalogue.Catalogue, id: String, digit: String) -> Nil {
  let assert Ok(digest) = access.credential_digest(string.repeat(digit, 64))
    as "a fixture digest is valid"
  let assert Ok(_) = access.create_member(store, id, id, digest)
    as "a fixture reader is created"
  Nil
}

/// Stops the registry and waits for it to exit, so the catalogue it owns can be
/// closed afterwards.
fn stop(registry: manager.Manager(instance)) -> Nil {
  let watch = process.monitor(manager.pid(registry))
  manager.shutdown(registry)
  let assert Ok(process.ProcessDown(..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(2000)
    as "the registry exits within the test deadline"
  Nil
}

/// A copy at the given point, covering one record and one brief.
fn copy_at(
  generation: Int,
  lineage: Int,
  cards: String,
  view: String,
) -> insights.Copy {
  insights.Copy(
    generation:,
    lineage:,
    status: insights.Current,
    covers: Some(insights.Covers(entry: "e1", seq: 10, at: 100, brief: 2)),
    newer_records: 0,
    records_at: 120,
    model: Some("model-a"),
    written_at: 130,
    cards:,
    view:,
  )
}

/// The one head the registry returns for a session that has a copy.
fn the_head(
  registry: manager.Manager(instance),
  id: String,
  reader: String,
) -> insights.Head {
  let assert Ok([head]) =
    manager.insight_heads(registry, [id], reader_id: reader)
    as "the session has a copy"
  head
}

// --- known senders (protocol-change/135, section 10b) -----------------------

pub fn only_principals_this_catalogue_holds_are_known_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9201)
  let relayed = saved(store, 9202)
  reader(store, alice, "a")
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() {
      catalogue.relay_import_in_transaction(
        store,
        "laptop",
        relayed.id,
        op: "0192f3c1",
        now_ms: 1000,
      )
    })
    as "the second session is marked as relayed"
  let registry = start(store)
  let named = [alice, "someone-else", "", "an:invalid:id"]

  // A member this catalogue holds is known. An unknown principal, the empty
  // id and an id no catalogue could hold are not.
  let assert Ok(known) = manager.insight_known(registry, record.id, named)
    as "the session's senders are read"
  assert insight_record.is_known(known, alice)
  assert !insight_record.is_known(known, "someone-else")
  assert !insight_record.is_known(known, "")
  assert !insight_record.is_known(known, "an:invalid:id")

  // A relayed session stores remote authors under local ids, so nobody is
  // known in it, a held principal included.
  let assert Ok(nobody) = manager.insight_known(registry, relayed.id, named)
    as "the relayed session's senders are read"
  assert !insight_record.is_known(nobody, alice)

  // More names than one registry turn may read are refused, none of them read.
  let crowd =
    list.repeat(Nil, insight_host.senders_most + 1)
    |> list.index_map(fn(_, n) { "p-" <> int.to_string(n) })
  assert manager.insight_known(registry, record.id, crowd)
    == Error(manager.InsightsUnavailable)
  stop(registry)
  let assert Ok(Nil) = catalogue.close(store) as "the catalogue closes"
}

// --- by example -------------------------------------------------------------

pub fn a_written_copy_is_read_back_as_raw_columns_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9101)
  let registry = start(store)

  // A session with no copy is left out of heads and has no view.
  assert manager.insight_heads(registry, [record.id], reader_id: alice)
    == Ok([])
  assert manager.insight_view(registry, record.id, reader_id: alice) == Ok(None)

  // The copy is stored as the machine sent it, and the registry parses nothing.
  manager.write_insight_copy(
    registry,
    record.id,
    copy_at(0, 1, "cards-one", "view-one"),
  )
  let head = the_head(registry, record.id, alice)
  assert head.session_id == record.id
  assert head.cards == "cards-one"
  assert head.caught_up == None
  assert head.row.generation == 0
  assert head.row.lineage == 1
  assert head.row.revision == 1
  assert string.length(head.row.nonce) == 32

  let assert Ok(Some(read)) =
    manager.insight_view(registry, record.id, reader_id: alice)
    as "the view is read for the one session"
  assert read.view == "view-one"
  assert read.row == head.row

  // A session that is not registered is left out of a many-session read.
  assert manager.insight_heads(
      registry,
      ["no-such-session", record.id],
      reader_id: alice,
    )
    == Ok([head])

  // A batch of exactly 24 is read, and a batch over 24 is refused before any
  // row is read.
  assert result.is_ok(manager.insight_heads(
    registry,
    list.repeat(record.id, 24),
    reader_id: alice,
  ))
  let many = list.repeat(record.id, 25)
  assert manager.insight_heads(registry, many, reader_id: alice)
    == Error(manager.InsightsRead(insights.TooManySessions(24)))

  // A copy from an older point cannot replace the newer one, and the registry
  // drops its outcome.
  manager.write_insight_copy(registry, record.id, copy_at(0, 0, "old", "old"))
  assert the_head(registry, record.id, alice).cards == "cards-one"

  // A newer copy replaces the old one and raises the revision.
  manager.write_insight_copy(
    registry,
    record.id,
    copy_at(0, 2, "cards-two", "view-two"),
  )
  let newer = the_head(registry, record.id, alice)
  assert newer.cards == "cards-two"
  assert newer.row.revision == 2
  assert newer.row.nonce == head.row.nonce
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn presses_marks_and_erase_apply_to_one_reader_only_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9102)
  reader(store, alice, "a")
  reader(store, bob, "b")
  let registry = start(store)
  manager.write_insight_copy(registry, record.id, copy_at(3, 5, "c", "v"))
  let row = the_head(registry, record.id, alice).row

  // A press is capped at what the copy covers and stored for one reader.
  let press =
    insights.Press(
      session_id: record.id,
      reader_id: alice,
      generation: 3,
      lineage: 5,
      nonce: row.nonce,
      seq: 10,
      brief: 2,
      at: 100,
      pressed_at: 140,
    )
  assert manager.insight_press(registry, [press])
    == Ok([insights.Stored(10, 2, 100, insights.AsRequested)])
  let assert Some(mark) = the_head(registry, record.id, alice).caught_up
    as "alice is caught up"
  assert mark.seq == 10
  assert the_head(registry, record.id, bob).caught_up == None

  // A press for another view of the session is skipped, and a batch over 24
  // is refused whole.
  let stale = insights.Press(..press, nonce: other_nonce)
  assert manager.insight_press(registry, [stale])
    == Ok([insights.Skipped(insights.StaleView)])
  assert manager.insight_press(registry, list.repeat(press, 25))
    == Error(manager.InsightsPress(insights.TooManyPresses(24)))

  // A mark is one reader's, and a mark on the wrong view changes nothing.
  let request =
    manager.InsightMark(
      session_id: record.id,
      reader_id: alice,
      generation: 3,
      lineage: 5,
      nonce: row.nonce,
      change: insights.Put("b1.r2", insights.Useful),
      marked_at: 150,
    )
  assert manager.insight_mark(registry, request)
    == Ok(insights.Marked(evicted: None))
  assert manager.insight_mark(
      registry,
      manager.InsightMark(..request, nonce: other_nonce),
    )
    == Ok(insights.Refused(insights.MarkStaleView))
  assert manager.insight_marks(registry, record.id, reader_id: alice)
    == Ok([insights.LineMark("b1.r2", 3, insights.Useful, 150)])
  assert manager.insight_marks(registry, record.id, reader_id: bob) == Ok([])

  // Erase writes the stub of the next generation and removes every reader's
  // marks and caught-up marks. An older stub then removes nothing.
  assert manager.insight_erase(
      registry,
      record.id,
      insights.Stub(generation: 4, lineage: 5, at: 200),
    )
    == Ok(insights.Erased(2))
  assert manager.insight_marks(registry, record.id, reader_id: alice) == Ok([])
  let erased = the_head(registry, record.id, alice)
  assert erased.caught_up == None
  assert erased.row.status == insights.Off
  assert manager.insight_erase(
      registry,
      record.id,
      insights.Stub(generation: 3, lineage: 5, at: 210),
    )
    == Ok(insights.Superseded)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// --- the mark rules as a model ---------------------------------------------

/// What a generated sequence does to one reader's marks on one session.
type Command {
  /// Puts a mark on a card of the view as it is now.
  Put(card: Int, mark: insights.Mark)

  /// Clears a card's mark, which is allowed whether or not it has one.
  Clear(card: Int)

  /// A rewind: the copy is written again at the next lineage.
  Rewind

  /// A put made against the view as it was before the last rewind.
  PutOldView(card: Int, mark: insights.Mark)
}

/// The rules, as data: the reader's marks by card and the copy's lineage.
type Model {
  Model(marks: Dict(Int, insights.Mark), lineage: Int, rewinds: Int)
}

/// The registry under test and the view token of the one session's copy.
type Sut {
  Sut(
    store: catalogue.Catalogue,
    registry: manager.Manager(String),
    id: String,
    nonce: String,
  )
}

const campaign_seed = 1135

const runs = 40

const longest = 25

fn card_id(card: Int) -> String {
  "b1.r" <> int.to_string(card)
}

fn generated_mark() -> qcheck.Generator(insights.Mark) {
  qcheck.bounded_int(0, 2)
  |> qcheck.map(fn(pick) {
    case pick {
      0 -> insights.Useful
      1 -> insights.Noise
      _ -> insights.Wrong
    }
  })
}

fn command() -> qcheck.Generator(Command) {
  qcheck.from_weighted_generators(
    #(5, qcheck.map2(qcheck.bounded_int(0, 3), generated_mark(), Put)),
    [
      #(3, qcheck.map(qcheck.bounded_int(0, 3), Clear)),
      #(2, qcheck.constant(Rewind)),
      #(2, qcheck.map2(qcheck.bounded_int(0, 3), generated_mark(), PutOldView)),
    ],
  )
}

fn new_sut() -> Sut {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9103)
  reader(store, alice, "a")
  let registry = start(store)
  manager.write_insight_copy(registry, record.id, copy_at(0, 1, "c", "v"))
  let nonce = the_head(registry, record.id, alice).row.nonce
  Sut(store:, registry:, id: record.id, nonce:)
}

fn request(sut: Sut, lineage: Int, change: insights.MarkChange, at: Int) {
  manager.InsightMark(
    session_id: sut.id,
    reader_id: alice,
    generation: 0,
    lineage:,
    nonce: sut.nonce,
    change:,
    marked_at: at,
  )
}

fn violation(tag: String, detail: String) -> statem.Violation {
  statem.Violation(tag:, detail:)
}

/// Compares an answer with the rule's, naming the rule.
fn agree(tag: String, got: a, wanted: a) -> Result(Nil, statem.Violation) {
  case got == wanted {
    True -> Ok(Nil)
    False ->
      Error(violation(
        tag,
        "expected "
          <> string.inspect(wanted)
          <> " but got "
          <> string.inspect(got),
      ))
  }
}

/// What the registry says the reader's marks are, as the model draws them.
fn stored(
  sut: Sut,
) -> Result(List(#(String, insights.Mark)), statem.Violation) {
  manager.insight_marks(sut.registry, sut.id, reader_id: alice)
  |> result.map(fn(rows) {
    rows
    |> list.map(fn(row) { #(row.card_id, row.mark) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  })
  |> result.map_error(fn(error) {
    violation("read-failed", string.inspect(error))
  })
}

fn wanted(model: Model) -> List(#(String, insights.Mark)) {
  model.marks
  |> dict.to_list
  |> list.map(fn(pair) { #(card_id(pair.0), pair.1) })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

fn next_model(model: Model, command: Command) -> Model {
  case command {
    Put(card, mark) ->
      Model(..model, marks: dict.insert(model.marks, card, mark))
    Clear(card) -> Model(..model, marks: dict.delete(model.marks, card))
    Rewind ->
      Model(..model, lineage: model.lineage + 1, rewinds: model.rewinds + 1)
    PutOldView(..) -> model
  }
}

fn execute(
  sut: Sut,
  model: Model,
  command: Command,
) -> Result(Sut, statem.Violation) {
  use answer <- result.try(run(sut, model, command))
  use Nil <- result.try(answer)
  use rows <- result.try(stored(sut))

  // Whatever the command was, the reader's marks are the model's: one mark a
  // card, a put replaces, a clear removes, a stale put changes nothing.
  use Nil <- result.try(agree("marks", rows, wanted(next_model(model, command))))

  // Another reader never sees alice's marks, whatever alice did.
  let other = manager.insight_marks(sut.registry, sut.id, reader_id: bob)
  use Nil <- result.try(agree("isolation", other, Ok([])))
  Ok(sut)
}

/// Runs one command and checks its own answer, before the marks are read.
fn run(
  sut: Sut,
  model: Model,
  command: Command,
) -> Result(Result(Nil, statem.Violation), statem.Violation) {
  let called = fn(lineage, change) {
    manager.insight_mark(sut.registry, request(sut, lineage, change, 500))
    |> result.map_error(fn(error) {
      violation("call-failed", string.inspect(error))
    })
  }
  case command {
    Put(card, mark) -> {
      use got <- result.try(called(
        model.lineage,
        insights.Put(card_id(card), mark),
      ))
      Ok(case got {
        insights.Marked(_) -> Ok(Nil)
        other -> Error(violation("put-refused", string.inspect(other)))
      })
    }
    Clear(card) -> {
      use got <- result.try(called(model.lineage, insights.Clear(card_id(card))))
      Ok(agree("clear", got, insights.Cleared))
    }
    Rewind -> {
      manager.write_insight_copy(
        sut.registry,
        sut.id,
        copy_at(0, model.lineage + 1, "c", "v"),
      )
      Ok(Ok(Nil))
    }
    PutOldView(card, mark) -> {
      let old = model.lineage - 1
      use got <- result.try(called(old, insights.Put(card_id(card), mark)))
      Ok(agree("old-view", got, insights.Refused(insights.MarkStaleView)))
    }
  }
}

fn teardown(sut: Sut) -> Nil {
  stop(sut.registry)
  let assert Ok(Nil) = catalogue.close(sut.store)
    as "the catalogue closes after the registry stops"
  Nil
}

fn spec() -> statem.Spec(Model, Command, Sut) {
  statem.Spec(
    initial: Model(marks: dict.new(), lineage: 1, rewinds: 0),
    command: fn(_) { command() },
    // An old-view put means something only after a rewind, so the generator
    // may draw one earlier and be redrawn.
    precondition: fn(model, command) {
      case command, model.rewinds {
        PutOldView(..), 0 -> statem.Reject
        _, _ -> statem.Admit
      }
    },
    next_model:,
    new_sut:,
    execute:,
    finish: fn(_, _) { Ok(Nil) },
    teardown:,
  )
}

pub fn generated_mark_sequences_follow_the_one_mark_rule_test() {
  let config =
    statem.default_config(seed: campaign_seed)
    |> statem.with_test_count(runs)
    |> statem.with_max_commands(longest)
  case statem.check(spec(), config) {
    Ok(Nil) -> Nil

    // EUnit clips a long panic message, so the report also goes to standard
    // error.
    Error(failure) -> {
      let report = statem.report(failure, string.inspect)
      io.println_error(report)
      panic as report
    }
  }
}

// --- the log line for a copy write -------------------------------------------

/// A string that must never reach a log line: it fills the copy's cards, view
/// and model, which are the fields a line is forbidden to carry.
const sentinel = "SENTINEL-must-not-be-logged"

/// A copy whose free-text parts all hold the sentinel.
fn sentinel_copy() -> insights.Copy {
  insights.Copy(..copy_at(3, 4, sentinel, sentinel), model: Some(sentinel))
}

/// Every key and value a note carries, rendered as one string. The test
/// renders with `string.inspect`, which the daemon itself never does to a copy.
fn rendered(note: #(level.Level, String, List(field.Field))) -> String {
  string.inspect(note.2)
}

pub fn every_copy_outcome_maps_to_its_event_test() {
  let copy = sentinel_copy()
  let over = insights.ViewOver(9)
  let dropped = Some(level.Info)
  let failed = Some(level.Warning)

  // The two ordinary ends of a write say nothing.
  assert manager.copy_note("s", copy, insights.Written(1)) == None
  assert manager.copy_note("s", copy, insights.CopyTooLarge(1, over)) == None

  // A copy dropped for age or custody is an information line.
  let events = [
    #(insights.Stale, "stale"),
    #(insights.NoSuchSession, "no_such_session"),
    #(insights.MovedAway, "moved_away"),
  ]
  list.each(events, fn(pair) {
    let assert Some(note) = manager.copy_note("s", copy, pair.0)
      as "a dropped copy has a note"
    assert Some(note.0) == dropped
    assert note.1 == "daemon.insight_copy_dropped"
    assert list.contains(note.2, field.ident("outcome", pair.1))
    assert list.contains(note.2, field.ident("session", "s"))
    assert list.contains(note.2, field.count("generation", 3))
    assert list.contains(note.2, field.count("lineage", 4))
  })

  // A copy refused or lost is a warning, and a storage error carries no text.
  let assert Some(storage) =
    manager.copy_note("s", copy, insights.StorageError("bound: " <> sentinel))
  assert Some(storage.0) == failed
  assert storage.1 == "daemon.insight_copy_failed"
  assert list.contains(storage.2, field.ident("outcome", "storage_error"))

  let assert Some(invalid) =
    manager.copy_note(
      "s",
      copy,
      insights.Invalid(insights.Model, insights.Replaced(7)),
    )
  assert Some(invalid.0) == failed
  assert invalid.1 == "daemon.insight_copy_failed"
  assert list.contains(invalid.2, field.ident("outcome", "invalid"))
  assert list.contains(invalid.2, field.ident("field", "model"))
  assert list.contains(invalid.2, field.ident("replacement", "replaced"))
  assert list.contains(invalid.2, field.count("revision", 7))
}

pub fn a_failed_replacement_names_no_revision_and_no_reason_test() {
  let labels = [
    #(insights.ReplacementStale, "stale"),
    #(insights.ReplacementNoSuchSession, "no_such_session"),
    #(insights.ReplacementMovedAway, "moved_away"),
    #(insights.ReplacementFailed(sentinel), "failed"),
    #(insights.NoPoint, "no_point"),
  ]
  list.each(labels, fn(pair) {
    let assert Some(note) =
      manager.copy_note(
        "s",
        sentinel_copy(),
        insights.Invalid(insights.Nonce, pair.0),
      )
    assert list.contains(note.2, field.ident("replacement", pair.1))
    assert !list.any(note.2, fn(f) { f.key == "revision" })
    assert !string.contains(rendered(note), sentinel)
  })
}

pub fn no_note_carries_the_copy_text_test() {
  let copy = sentinel_copy()
  let outcomes = [
    insights.Written(1),
    insights.CopyTooLarge(1, insights.CardsOver(9)),
    insights.Stale,
    insights.NoSuchSession,
    insights.MovedAway,
    insights.StorageError(sentinel),
    insights.Invalid(insights.Model, insights.ReplacementFailed(sentinel)),
    insights.Invalid(insights.CardId, insights.NoPoint),
  ]
  list.each(outcomes, fn(outcome) {
    case manager.copy_note("s", copy, outcome) {
      None -> Nil
      Some(note) -> {
        assert !string.contains(rendered(note), sentinel)
      }
    }
  })

  // A real invalid write, whose outcome the storage layer built, is clean too.
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9103)
  let bad = insights.Copy(..sentinel_copy(), model: Some(""))
  let outcome = insights.write_copy(store, record.id, bad)
  let assert insights.Invalid(field: insights.Model, ..) = outcome
    as "an empty model is refused"
  let assert Some(note) = manager.copy_note(record.id, bad, outcome)
    as "the refusal has a note"
  assert !string.contains(rendered(note), sentinel)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_stale_copy_write_leaves_the_registry_answering_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 9102)
  let registry = start(store)
  manager.write_insight_copy(registry, record.id, copy_at(0, 2, "new", "new"))

  // The older copy is Stale, so the registry logs it and changes nothing.
  manager.write_insight_copy(registry, record.id, copy_at(0, 1, "old", "old"))
  assert process.is_alive(manager.pid(registry))
  assert the_head(registry, record.id, alice).cards == "new"
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}
