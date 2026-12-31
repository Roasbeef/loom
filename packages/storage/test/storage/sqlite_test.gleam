//// Smoke tests for the SQLite backend: open, commit, read back, plan,
//// lease lifecycle, reopen persistence. The full cross-backend behavior
//// matrix lives in the conformance package.

import core/clock
import core/entry.{type Entry}
import core/ids
import core/json
import core/register
import core/tx.{InsertEntry, InsertUsage, SetRegister, Tx}
import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import simplifile
import sqlight
import storage/internal/register_query
import storage/sqlite
import storage/storage
import support/fixtures

fn fresh_path(name: String) -> String {
  let _ = simplifile.create_directory_all("build/test_db")
  let path = "build/test_db/" <> name <> ".db"
  let _ = simplifile.delete(path)
  let _ = simplifile.delete(path <> "-wal")
  let _ = simplifile.delete(path <> "-shm")
  path
}

fn open_store(name: String, owner: String) {
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path: fresh_path(name), owner:),
      clock.stepping(from: 10_000, by: 1),
    )
  store
}

pub fn commit_and_read_back_test() {
  let store = open_store("smoke", "w1")
  let ctx = fixtures.new_ctx()
  let #(a, ctx) = fixtures.message_entry(ctx, None, "a")
  let #(b, ctx) = fixtures.message_entry(ctx, Some(a.id), "b")
  let #(row, _ctx) = fixtures.usage_row(ctx, Some(b.id), 50)
  let assert Ok(result) =
    storage.commit(
      store,
      Tx(
        writes: [
          InsertEntry(a),
          InsertEntry(b),
          InsertUsage(row),
          SetRegister(
            register.StrandLeaf,
            "main",
            register.leaf_value(Some(b.id)),
          ),
        ],
        expected: [],
      ),
    )
  assert result.first_seq == 1
  assert result.seqs == [1, 2, 3, 4]

  let assert Ok(found) = storage.get_entries(store, [a.id, b.id])
  let assert Ok(stored_b) = dict.get(found, b.id)
  assert stored_b.seq == 2
  assert stored_b.parent == Some(a.id)

  let assert Ok(Some(cell)) =
    storage.get_register(store, register.StrandLeaf, "main")
  assert cell.seq == 4
  assert register.read_leaf(cell.value) == Ok(Some(b.id))

  let assert Ok(rows) = storage.scan_usage(store, storage.usage_scan())
  let assert [stored_row] = rows
  assert stored_row.seq == 3
  assert stored_row.entry_id == Some(b.id)
  assert stored_row.usage == row.usage
  assert stored_row.details == row.details

  let assert Ok(stats) = storage.stats(store)
  assert stats.message_count == 2
  assert stats.usage == row.usage

  let assert Ok(scanned) =
    storage.scan_branch(store, storage.branch_scan(from: b.id))
  assert list.map(scanned, fn(entry) { entry.id }) == [b.id, a.id]

  let assert Ok(Nil) = storage.close(store)
  // Idempotent.
  assert storage.close(store) == Ok(Nil)
}

pub fn branch_plan_drives_from_branch_entries_test() {
  let store = open_store("plan", "w1")
  // Both page-query variants — the DESC plan every NewestFirst scan uses
  // and the ASC plan every OldestFirst scan uses — must drive from
  // branch_entries through the covering seq index, probe entries by
  // primary key, and use neither a temp sort nor an entries scan.
  list.each([storage.NewestFirst, storage.OldestFirst], fn(order) {
    let assert Ok(lines) = sqlite.scan_branch_plan(store.handle, order)
    let plan = string.join(lines, with: "\n")
    let assert [first_step, ..rest] = lines
    assert string.contains(
      first_step,
      "SEARCH b USING COVERING INDEX ix_be_seq",
    )
    assert list.any(rest, fn(line) {
      string.contains(line, "SEARCH e USING PRIMARY KEY")
    })
    assert !string.contains(plan, "TEMP B-TREE")
    assert !string.contains(plan, "SCAN e")
  })
  let assert Ok(Nil) = storage.close(store)
}

// Kind-filtered scans read only matching payloads. The branch index carries
// kinds independently, so unrelated damage must not force their decoding.
pub fn kind_filtered_scan_does_not_decode_excluded_payloads_test() {
  let path = fresh_path("kind_payloads")
  let assert Ok(store) =
    sqlite.open(sqlite.config(path:, owner: "w1"), clock.fixed(at: 10_000))
    as "the kind-filter store opens"
  let #(old, ctx) = fixtures.message_entry(fixtures.new_ctx(), None, "old")
  let #(checkpoint, ctx) =
    fixtures.compaction_entry(ctx, Some(old.id), "summary")
  let #(new, _ctx) = fixtures.message_entry(ctx, Some(checkpoint.id), "new")
  let assert Ok(_) =
    storage.commit(
      store,
      Tx(writes: list.map([old, checkpoint, new], InsertEntry), expected: []),
    )
    as "the indexed branch is durable"
  let assert Ok(conn) = sqlight.open(path) as "the fixture can damage payloads"
  let assert Ok(_) =
    sqlight.query(
      "UPDATE entries SET payload = ?1 WHERE id IN (?2, ?3)",
      on: conn,
      with: [
        sqlight.blob(<<"invalid JSON":utf8>>),
        sqlight.text(ids.entry_id_to_string(old.id)),
        sqlight.text(ids.entry_id_to_string(new.id)),
      ],
      expecting: decode.dynamic,
    )
    as "both excluded message payloads are invalid"
  let assert Ok(Nil) = sqlight.close(conn) as "the fixture mutation finishes"
  list.each([storage.NewestFirst, storage.OldestFirst], fn(order) {
    let query =
      storage.branch_scan(new.id)
      |> storage.branch_order(order)
      |> storage.branch_stop_at_kind(storage.Compaction)
      |> storage.branch_kind(storage.Compaction)
      |> storage.branch_limit(1)
    let assert Ok(found) = storage.scan_branch(store, query)
      as "only the matching compaction payload is decoded"
    assert list.map(found, fn(item) { item.id }) == [checkpoint.id]
  })

  // Filtering must not hide damage in a payload the caller actually requests.
  let assert Error(storage.CorruptRow(_)) =
    storage.scan_branch(
      store,
      storage.branch_scan(new.id) |> storage.branch_kind(storage.Message),
    )
    as "a matching malformed payload still fails the total decoder"
  let assert Ok(Nil) = storage.close(store) as "the kind-filter store closes"
}

// A page comes back under `LIMIT fetch_cap`, and whether to fetch another
// is decided from that page alone: a row sitting at the last place the cap
// allows is what says the page came back full. That is a bounded question,
// and getting its boundary wrong truncates a chain at the page size while
// every shorter scan in the suite stays green — so the boundary is pinned
// from both sides. 256 is `sqlite.gleam`'s private `page_size`.
pub fn scan_crosses_the_page_boundary_test() {
  let page_size = 256
  list.each([page_size - 1, page_size, page_size + 1], fn(length) {
    let store = open_store("pages_" <> int.to_string(length), "w1")
    let empty: #(List(Entry), fixtures.Ctx) = #([], fixtures.new_ctx())
    let #(chain, _ctx) =
      int.range(from: 0, to: length, with: empty, run: fn(acc, n) {
        let #(built, ctx) = acc
        let parent = case built {
          [] -> None
          [previous, ..] -> Some(previous.id)
        }
        let #(entry, ctx) =
          fixtures.message_entry(ctx, parent, "m" <> int.to_string(n))
        #([entry, ..built], ctx)
      })
    let assert [tip, ..] = chain
    let assert Ok(_result) =
      storage.commit(
        store,
        Tx(writes: list.map(list.reverse(chain), InsertEntry), expected: []),
      )
    let assert Ok(scanned) =
      storage.scan_branch(store, storage.branch_scan(from: tip.id))
    assert list.length(scanned) == length

    // Filtered pages use a different covering index, but must cross the same
    // exact page boundary without dropping or repeating a matching row.
    list.each([storage.NewestFirst, storage.OldestFirst], fn(order) {
      let query =
        storage.branch_scan(from: tip.id)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_order(order)
      let assert Ok(filtered) = storage.scan_branch(store, query)
        as "kind-filtered pages traverse the whole matching chain"
      let expected = case order {
        storage.NewestFirst -> chain
        storage.OldestFirst -> list.reverse(chain)
      }
      assert list.map(filtered, fn(item) { item.id })
        == list.map(expected, fn(item) { item.id })
    })
    let assert Ok(Nil) = storage.close(store)
  })
}

pub fn reopen_preserves_data_test() {
  let path = fresh_path("reopen")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "w1"),
      clock.stepping(from: 10_000, by: 1),
    )
  let ctx = fixtures.new_ctx()
  let #(a, _ctx) = fixtures.message_entry(ctx, None, "a")
  let assert Ok(_) =
    storage.commit(store, Tx(writes: [InsertEntry(a)], expected: []))
  let assert Ok(Nil) = storage.close(store)

  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "w2"),
      clock.stepping(from: 20_000, by: 1),
    )
  let assert Ok(found) = storage.get_entries(store, [a.id])
  let assert Ok(stored) = dict.get(found, a.id)
  assert stored.seq == 1
  // Seqs continue after the reopened session's high-water mark.
  let #(b, _ctx) =
    fixtures.message_entry(fixtures.new_ctx() |> advance(2), Some(a.id), "b")
  let assert Ok(result) =
    storage.commit(store, Tx(writes: [InsertEntry(b)], expected: []))
  assert result.first_seq == 2
  let assert Ok(Nil) = storage.close(store)
}

// Advances the fixture context so ids differ from ones minted earlier
// with the same seed.
fn advance(ctx: fixtures.Ctx, by: Int) -> fixtures.Ctx {
  case by <= 0 {
    True -> ctx
    False -> {
      let #(_, ctx) = fixtures.mint(ctx)
      advance(ctx, by - 1)
    }
  }
}

pub fn lease_held_refuses_second_open_test() {
  let path = fresh_path("lease_held")
  let assert Ok(store) =
    sqlite.open(sqlite.config(path:, owner: "w1"), clock.fixed(at: 10_000))
  let assert Error(sqlite.LeaseHeld(owner: "w1", expires_at_ms: _)) =
    sqlite.open(sqlite.config(path:, owner: "w2"), clock.fixed(at: 10_001))
  let assert Ok(Nil) = storage.close(store)
  // After close the lease is released and a new owner may open.
  let assert Ok(store) =
    sqlite.open(sqlite.config(path:, owner: "w2"), clock.fixed(at: 10_002))
  let assert Ok(Nil) = storage.close(store)
}

pub fn fenced_out_writer_commit_refused_test() {
  // The zombie-writer refusal: once an expired lease is stolen with a
  // bumped fence, the original writer's commit must fail with Faulted and
  // apply nothing — not even a seq. The cross-writer duel with renewal
  // and close semantics lives in the conformance package; this is the
  // backend's own regression test for the fence arithmetic.
  let path = fresh_path("fenced_commit")
  let assert Ok(zombie) =
    sqlite.open(
      sqlite.config(path:, owner: "w1") |> sqlite.lease_ttl(1000),
      clock.fixed(at: 10_000),
    )
  let ctx = fixtures.new_ctx()
  let #(a, ctx) = fixtures.message_entry(ctx, None, "a")
  let assert Ok(_) =
    storage.commit(zombie, Tx(writes: [InsertEntry(a)], expected: []))

  // The lease expires at 11_000; a second writer steals it after that.
  let assert Ok(thief) =
    sqlite.open(
      sqlite.config(path:, owner: "w2") |> sqlite.lease_ttl(1000),
      clock.fixed(at: 12_000),
    )

  // The fenced-out writer is refused in-band and leaves no row behind.
  let #(b, _ctx) = fixtures.message_entry(ctx, Some(a.id), "late b")
  let assert Error(tx.LeaseLost(held_by: Some("w2"))) =
    storage.commit(zombie, Tx(writes: [InsertEntry(b)], expected: []))
  let assert Ok(found) = storage.get_entries(thief, [b.id])
  assert dict.size(found) == 0
  // The refused commit consumed no seq: the thief's next write continues
  // directly after the last applied one.
  let #(c, _) =
    fixtures.message_entry(fixtures.new_ctx() |> advance(5), Some(a.id), "c")
  let assert Ok(result) =
    storage.commit(thief, Tx(writes: [InsertEntry(c)], expected: []))
  assert result.first_seq == 2

  // The fenced-out writer cannot renew its lease either.
  let assert Error(storage.BackendFault(_)) = sqlite.renew_lease(zombie.handle)
  let assert Ok(Nil) = storage.close(zombie)
  let assert Ok(Nil) = storage.close(thief)
}

pub fn failed_close_is_not_reported_as_success_on_retry_test() {
  let path = fresh_path("failed_close_retry")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "closing-writer") |> sqlite.busy_timeout(10),
      clock.fixed(at: 10_000),
    )
    as "the writer must acquire its lease"
  let assert Ok(blocker) = sqlight.open(path)
    as "the lock holder must open the same database"
  let assert Ok(Nil) = sqlight.exec("BEGIN IMMEDIATE", on: blocker)
    as "the lock must prevent the writer's lease deletion"

  // This refused BEGIN has neither read nor claimed the existing writer lease.
  // Its native lock refusal is distinct from failures after acquiring custody.
  let assert Error(sqlite.AdmissionBusy) =
    sqlite.open(
      sqlite.config(path:, owner: "admission-probe") |> sqlite.busy_timeout(10),
      clock.fixed(at: 10_000),
    )
    as "native write-lock contention is a typed pre-ownership refusal"
  let assert Error(failure) = storage.close(store)
    as "close must report that its lease deletion failed"

  // The connection is sealed even when lease deletion fails. Releasing
  // the other lock cannot make this closed handle retry the deletion.
  let assert Ok(Nil) = sqlight.exec("ROLLBACK", on: blocker)
    as "the blocker must release its write lock"
  let assert Ok(Nil) = sqlight.close(blocker)
    as "the blocker connection must close"
  assert storage.close(store) == Error(failure)
    as "a repeated close must retain the original failed outcome"
  assert sqlite.retire_closed(store.handle) == Error(failure)
    as "actor retirement cannot erase a failed lease release"
  assert storage.stats(store) == Error(storage.HandleClosed)
  let assert Error(sqlite.LeaseHeld(owner: "closing-writer", ..)) =
    sqlite.open(
      sqlite.config(path:, owner: "replacement"),
      clock.fixed(at: 10_001),
    )
    as "the failed close must not claim to have released the retained lease"
}

pub fn quoted_writer_identity_closes_idempotently_test() {
  let path = fresh_path("quoted_close_owner")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "writer's incarnation"),
      clock.fixed(at: 10_000),
    )
    as "a quoted owner is a literal lease identity"
  assert storage.close(store) == Ok(Nil)
  assert storage.close(store) == Ok(Nil)
  let assert Ok(replacement) =
    sqlite.open(
      sqlite.config(path:, owner: "replacement"),
      clock.fixed(at: 10_001),
    )
    as "the quoted owner's successful close must release its lease"
  assert storage.close(replacement) == Ok(Nil)
}

pub fn owned_actor_retires_only_after_successful_close_test() {
  let store = open_store("owned_retirement", "owned-writer")
  let assert Ok(pid) = process.subject_owner(store.handle)
    as "store has a local owner"
  let watch = process.monitor(pid)
  let assert Error(storage.BackendFault(_)) = sqlite.retire_closed(store.handle)
    as "retirement cannot bypass live storage ownership"
  let assert Ok(_) = storage.stats(store)
    as "refused retirement leaves reads available"
  assert storage.close(store) == Ok(Nil)
  assert storage.close(store) == Ok(Nil)
  assert sqlite.retire_closed(store.handle) == Ok(Nil)

  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(1000)
    as "successful retirement includes normal actor exit"
  assert !process.is_alive(pid)
}

// How one racer in the concurrent-create test ended: an opened (and then
// closed) handle, an in-band refusal, or the corruption/crash outcomes
// the M3-05 fix forbids.
type Racer {
  RacerOpened
  RacerRefused
  RacerCorrupt
}

// Waits for one outcome per racer, ending the moment the last of them has
// answered. A racer's own exit is selected alongside its reply: an abnormal
// exit is the crash this test forbids, and a normal one is the already-sent
// reply's process retiring, which carries no outcome of its own and is
// simply dropped.
fn collect_racers(
  results: process.Subject(Racer),
  monitors: List(process.Monitor),
  seen: List(Racer),
) -> List(Racer) {
  case list.length(seen) == list.length(monitors) {
    True -> seen
    False -> {
      let selector =
        list.fold(monitors, process.new_selector(), fn(selector, monitor) {
          process.select_specific_monitor(selector, monitor, fn(down) {
            Error(down.reason)
          })
        })
        |> process.select_map(results, Ok)

      let assert Ok(event) = process.selector_receive(selector, 600_000)
        as "a racer must either answer or exit within the outer bound"

      case event {
        Ok(outcome) -> collect_racers(results, monitors, [outcome, ..seen])
        Error(process.Normal) -> collect_racers(results, monitors, seen)
        Error(reason) ->
          panic as {
            "a racer crashed instead of answering: " <> string.inspect(reason)
          }
      }
    }
  }
}

// M3-05: N processes racing to create the same fresh session file must
// yield exactly one catalog row, and every racer must get an in-band
// answer — before the fix, unserialized creators inserted several catalog
// rows (bricking the file forever) and one could die on the binding's
// unhandled '$busy' clause instead of returning `OpenFailed`.
pub fn racing_creates_write_one_catalog_row_test() {
  let path = fresh_path("create_race")
  let results = process.new_subject()
  let racers = [1, 2, 3, 4, 5, 6, 7, 8]
  // Each racer is monitored from the moment it is spawned, so a crash is
  // an event this test can wait for rather than a reply that never comes.
  let monitors =
    list.map(racers, fn(n) {
      let racer =
        process.spawn_unlinked(fn() {
          let opened =
            sqlite.open(
              sqlite.config(path:, owner: "racer-" <> int.to_string(n)),
              clock.stepping(from: 10_000, by: 1),
            )
          let outcome = case opened {
            Ok(store) -> {
              let _ = storage.close(store)
              RacerOpened
            }
            // Losing the lease race or timing out on the write lock are the
            // in-band answers contention is allowed to produce.
            Error(sqlite.AdmissionBusy)
            | Error(sqlite.LeaseHeld(..))
            | Error(sqlite.OpenFailed(..)) -> RacerRefused
            Error(sqlite.CorruptSession(..))
            | Error(sqlite.UnsupportedVersion(..)) -> RacerCorrupt
          }
          process.send(results, outcome)
        })

      process.monitor(racer)
    })

  // Every racer must reply — a missing reply means one crashed rather
  // than returning an `OpenError`.
  //
  // The wait is on the racers themselves, not on a clock. A monitor for
  // each one turns "crashed instead of answering" into a message rather
  // than into the absence of one, so the loop below ends as soon as the
  // last racer has spoken however long the contended file kept it. The
  // ten-minute bound is only there so a genuine hang fails the suite
  // instead of stalling it; the previous fixed ten seconds was an
  // assertion about scheduler load, and it failed under it.
  let outcomes = collect_racers(results, monitors, [])
  assert !list.any(outcomes, fn(outcome) { outcome == RacerCorrupt })
  assert list.any(outcomes, fn(outcome) { outcome == RacerOpened })

  // Exactly one catalog row made it in, and the file is not bricked: it
  // still opens and answers.
  let assert Ok(conn) = sqlight.open(path)
  let assert Ok([rows]) =
    sqlight.query(
      "SELECT COUNT(*) FROM session",
      on: conn,
      with: [],
      expecting: decode.at([0], decode.int),
    )
  assert rows == 1
  let assert Ok(Nil) = sqlight.close(conn)
  let assert Ok(survivor) =
    sqlite.open(
      sqlite.config(path:, owner: "after-the-dust"),
      clock.fixed(at: 900_000),
    )
  let assert Ok(stats) = storage.stats(survivor)
  assert stats.message_count == 0
  let assert Ok(Nil) = storage.close(survivor)
}

// A lease-free exact read must leave the live writer able to commit.
// URI metacharacters are a filename, never query options supplied to SQLite.
pub fn exact_read_preserves_writer_and_validates_source_test() {
  let path = fresh_path("history?mode=rw#source")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "live-writer"),
      clock.fixed(at: 10_000),
    )
    as "the source writer must open"
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 14))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
    as "the source must carry its canonical identity"
  let #(first, ctx) =
    fixtures.message_entry(fixtures.new_ctx(), None, "read canary")
  let assert Ok(_) =
    storage.commit(store, Tx(writes: [InsertEntry(first)], expected: []))
    as "the first source entry must commit"
  let assert Ok(stored) = sqlite.read_entry(path:, session:, entry: first.id)
    as "read-only lookup must work while the writer holds its lease"
  let assert Ok(entries) = storage.get_entries(store, [first.id])
    as "the live source must remain readable"
  assert dict.get(entries, first.id) == Ok(stored)
  let assert Error(storage.BackendFault(_)) =
    sqlite.read_entry(path:, session: foreign, entry: first.id)
    as "a stale locator must not return another session's payload"
  let #(second, _) =
    fixtures.message_entry(ctx, Some(first.id), "writer still owns lease")
  let assert Ok(_) =
    storage.commit(store, Tx(writes: [InsertEntry(second)], expected: []))
    as "exact reads must not steal the live writer's lease"
  let assert Ok(Nil) = storage.close(store)
    as "the original writer must close normally"
  let absent = fresh_path("history-missing")
  let assert Error(_) =
    sqlite.read_entry(path: absent, session:, entry: first.id)
    as "a missing source is an explicit failure"
  assert simplifile.is_file(absent) == Ok(False)
}

/// The path an exact read receives came from the search index's registry, and
/// a session file recorded there may since have been deleted or moved. SQLite
/// fails that read-only open with `SQLITE_CANTOPEN` and the binding then closes
/// the connection twice, so on a daemon serving several sessions from one
/// emulator the cost lands on whichever other connection is handed the freed
/// block. The refusal has to arrive before the open, and it names the path so
/// that it is distinguishable from SQLite's own error.
pub fn a_removed_registered_source_is_refused_before_the_open_test() {
  let #(session, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 21))
  let #(first, _) = fixtures.message_entry(fixtures.new_ctx(), None, "unread")
  let registered = fresh_path("exact-read-removed")
  let assert Error(storage.BackendFault(reason)) =
    sqlite.read_entry(path: registered, session:, entry: first.id)
    as "a registered source that is no longer there is refused"
  assert string.contains(reason, registered)
  assert string.contains(reason, "read-only")
  assert simplifile.is_file(registered) == Ok(False)
}

/// A read with neighbours returns the entry and up to `around` entries each
/// side in log order, oldest first, never more than `max_around`, and nothing
/// from a source that is not the named session.
pub fn read_entries_around_returns_neighbours_in_log_order_test() {
  let path = fresh_path("around")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "around-writer"),
      clock.fixed(at: 10_000),
    )
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 31))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
  let #(entries, _ctx) =
    list.fold(
      list.repeat(Nil, 9),
      #([], fixtures.new_ctx()),
      fn(acc: #(List(Entry), fixtures.Ctx), _) {
        let #(made, ctx) = acc
        let parent = case made {
          [latest, ..] -> Some(latest.id)
          [] -> None
        }
        let #(entry, ctx) =
          fixtures.message_entry(
            ctx,
            parent,
            "entry " <> int.to_string(list.length(made)),
          )
        let assert Ok(_) =
          storage.commit(store, Tx(writes: [InsertEntry(entry)], expected: []))
        #([entry, ..made], ctx)
      },
    )
  let ordered = list.reverse(entries)
  let assert [_, _, _, _, centre, ..] = ordered
  let assert Ok(Nil) = storage.close(store)

  let ids_of = fn(found: List(Entry)) {
    list.map(found, fn(entry) { entry.id })
  }
  let assert Ok(none) =
    sqlite.read_entries_around(path:, session:, entry: centre.id, around: 0)
  assert ids_of(none) == [centre.id]

  let assert Ok(two) =
    sqlite.read_entries_around(path:, session:, entry: centre.id, around: 2)
  assert ids_of(two) == ids_of(list.take(list.drop(ordered, 2), 5))

  // The window clamps at both ends of the log and at the cap.
  let assert Ok(wide) =
    sqlite.read_entries_around(path:, session:, entry: centre.id, around: 99)
  assert ids_of(wide) == ids_of(ordered)
  let assert Ok(negative) =
    sqlite.read_entries_around(path:, session:, entry: centre.id, around: -3)
  assert ids_of(negative) == [centre.id]

  let assert Error(storage.BackendFault(_)) =
    sqlite.read_entries_around(
      path:,
      session: foreign,
      entry: centre.id,
      around: 1,
    )
}

/// A bounded scan reads a session file while a writer still holds its lease,
/// newest first and no further than the query's limit, and refuses a source
/// that is not the named session. This is the read the memory overview takes,
/// which must never wait on a `remember` call.
pub fn scan_entries_at_reads_under_a_held_lease_and_checks_identity_test() {
  let path = fresh_path("scan-at")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "scan-writer"),
      clock.fixed(at: 10_000),
    )
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 41))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
  let #(_made, _ctx) =
    list.fold(
      list.repeat(Nil, 4),
      #([], fixtures.new_ctx()),
      fn(acc: #(List(Entry), fixtures.Ctx), _) {
        let #(made, ctx) = acc
        let parent = case made {
          [latest, ..] -> Some(latest.id)
          [] -> None
        }
        let #(entry, ctx) =
          fixtures.message_entry(
            ctx,
            parent,
            "entry " <> int.to_string(list.length(made)),
          )
        let assert Ok(_) =
          storage.commit(store, Tx(writes: [InsertEntry(entry)], expected: []))
        #([entry, ..made], ctx)
      },
    )

  // The writer is still open, so the lease is held while the scan runs.
  let query =
    storage.entry_scan()
    |> storage.entry_order(storage.NewestFirst)
    |> storage.entry_limit(2)
  let assert Ok(found) = sqlite.scan_entries_at(path:, session:, query:)
  assert list.map(found, fn(entry) { entry.seq }) == [4, 3]

  let assert Error(storage.BackendFault(_)) =
    sqlite.scan_entries_at(path:, session: foreign, query:)
  let assert Ok(Nil) = storage.close(store)
}

/// A register listing reads a session file while a writer still holds its
/// lease, returns only the prefix asked for, and refuses a source that is not
/// the named session.
pub fn list_registers_at_reads_under_a_held_lease_and_checks_identity_test() {
  let path = fresh_path("registers-at")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "registers-writer"),
      clock.fixed(at: 10_000),
    )
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 43))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
  let cell = fn(key) {
    SetRegister(
      ns: register.FactCustom,
      key:,
      value: register.value(json.String(key)),
    )
  }
  let assert Ok(_) =
    storage.commit(
      store,
      Tx(
        writes: [cell("queue/a"), cell("queue/b"), cell("other/c")],
        expected: [],
      ),
    )

  // The writer is still open, so the lease is held while the listing runs.
  let assert Ok(found) =
    sqlite.list_registers_at(
      path:,
      session:,
      ns: register.FactCustom,
      prefix: Some("queue/"),
    )
  assert list.map(found, fn(pair) { pair.0 }) == ["queue/a", "queue/b"]

  let assert Error(storage.BackendFault(_)) =
    sqlite.list_registers_at(
      path:,
      session: foreign,
      ns: register.FactCustom,
      prefix: Some("queue/"),
    )
  let assert Ok(Nil) = storage.close(store)
}

// --- export_closed (the cut a session move sends) --------------------------

// A closed session file with one committed entry, and the entry's id.
fn closed_session(name: String) -> #(String, ids.EntryId) {
  let path = fresh_path(name)
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "writer"),
      clock.stepping(from: 10_000, by: 1),
    )
  let #(entry, _ctx) = fixtures.message_entry(fixtures.new_ctx(), None, "moved")
  let assert Ok(_) =
    storage.commit(store, Tx(writes: [InsertEntry(entry)], expected: []))
  let assert Ok(Nil) = storage.close(store)
  #(path, entry.id)
}

// The lease rows a database file holds, as owner and fence.
fn lease_rows(path: String) -> List(#(String, Int)) {
  let assert Ok(conn) = sqlight.open(path) as "the file opens for inspection"
  let assert Ok(rows) =
    sqlight.query(
      "SELECT owner_id, fence FROM writer_lease",
      on: conn,
      with: [],
      expecting: {
        use owner <- decode.field(0, decode.string)
        use fence <- decode.field(1, decode.int)
        decode.success(#(owner, fence))
      },
    )
  let assert Ok(Nil) = sqlight.close(conn)
  rows
}

fn sha256_hex(path: String) -> String {
  let assert Ok(bytes) = simplifile.read_bits(path)
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn export_refuses_a_held_lease_and_leaves_nothing_behind_test() {
  let path = fresh_path("export_held")
  let copy = path <> ".move.op1"
  let _ = simplifile.delete(copy)
  let assert Ok(live) =
    sqlite.open(
      sqlite.config(path:, owner: "writer") |> sqlite.lease_ttl(60_000),
      clock.fixed(at: 10_000),
    )

  // A live writer's unexpired lease refuses the export.
  let assert Error(sqlite.RewriteLeaseHeld(owner: "writer", ..)) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 10_001),
    )
  assert simplifile.is_file(copy) == Ok(False)
  assert lease_rows(path) == [#("writer", 1)]
  let assert Ok(Nil) = storage.close(live)
}

pub fn export_copy_has_no_lease_and_the_original_keeps_the_claim_test() {
  let #(path, entry_id) = closed_session("export_unleased")
  let copy = path <> ".move.op1"
  let assert Ok(_digest) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 100_000),
    )

  // The lease never travels: the copy opens for any writer at once, and
  // what it holds is what the original held when it was cut.
  assert lease_rows(copy) == []
  assert lease_rows(path) == [#("move:op1", 1)]
  let assert Ok(received) =
    sqlite.open(
      sqlite.config(path: copy, owner: "importer"),
      clock.fixed(at: 100_001),
    )
  let assert Ok(found) = storage.get_entries(received, [entry_id])
  assert dict.size(found) == 1
  let assert Ok(Nil) = storage.close(received)

  // The claim in the original keeps every other opener out while the copy
  // is in flight.
  let assert Error(sqlite.LeaseHeld(owner: "move:op1", ..)) =
    sqlite.open(
      sqlite.config(path:, owner: "intruder"),
      clock.fixed(at: 100_002),
    )
}

pub fn export_digest_is_the_hash_of_the_copy_and_is_stable_test() {
  let #(path, _entry_id) = closed_session("export_digest")
  let copy = path <> ".move.op1"
  let assert Ok(first) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 100_000),
    )
  assert first == sha256_hex(copy)
  assert string.length(first) == 64

  // The same owner re-cuts the unchanged file over its own unexpired claim
  // and gets the same bytes: nothing in the copy depends on the clock, the
  // fence, or the earlier copy.
  let assert Ok(second) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 100_500),
    )
  assert second == first
  assert sha256_hex(copy) == first

  // A different owner is refused while the claim is unexpired.
  let assert Error(sqlite.RewriteLeaseHeld(owner: "move:op1", ..)) =
    sqlite.export_closed(
      path:,
      to: path <> ".move.op2",
      owner: "move:op2",
      clock: clock.fixed(at: 100_600),
    )
}

pub fn export_reaps_a_stale_partial_copy_and_recuts_test() {
  let #(path, entry_id) = closed_session("export_stale")
  let copy = path <> ".move.op1"

  // What a crashed cut leaves: a truncated destination and a journal.
  let assert Ok(Nil) = simplifile.write(copy, "SQLite format 3 truncated")
  let assert Ok(Nil) = simplifile.write(copy <> "-journal", "stale journal")
  let assert Ok(digest) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 100_000),
    )
  assert digest == sha256_hex(copy)
  assert simplifile.is_file(copy <> "-journal") == Ok(False)
  let assert Ok(received) =
    sqlite.open(
      sqlite.config(path: copy, owner: "importer"),
      clock.fixed(at: 100_001),
    )
  let assert Ok(found) = storage.get_entries(received, [entry_id])
  assert dict.size(found) == 1
  let assert Ok(Nil) = storage.close(received)
}

pub fn export_requires_an_existing_file_and_a_distinct_destination_test() {
  let path = fresh_path("export_absent")
  let assert Error(sqlite.RewriteFailed(..)) =
    sqlite.export_closed(
      path:,
      to: path <> ".move.op1",
      owner: "move:op1",
      clock: clock.fixed(at: 10_000),
    )
  assert simplifile.is_file(path) == Ok(False)

  let #(path, _entry_id) = closed_session("export_same_file")
  let assert Error(sqlite.RewriteFailed(..)) =
    sqlite.export_closed(
      path:,
      to: path,
      owner: "move:op1",
      clock: clock.fixed(at: 10_000),
    )
  assert simplifile.is_file(path) == Ok(True)
  assert lease_rows(path) == []
}

pub fn releasing_an_export_frees_the_original_for_its_next_writer_test() {
  let #(path, _entry_id) = closed_session("export_release")
  let copy = path <> ".move.op1"
  let assert Ok(_digest) =
    sqlite.export_closed(
      path:,
      to: copy,
      owner: "move:op1",
      clock: clock.fixed(at: 100_000),
    )
  assert lease_rows(path) == [#("move:op1", 1)]

  // Another owner's release does nothing: a move cannot free a claim that is
  // not its own.
  assert sqlite.release_export(path:, owner: "move:op2") == Ok(Nil)
  assert lease_rows(path) == [#("move:op1", 1)]

  // The owner's release removes the claim, and the session opens at once
  // instead of after the export's TTL. A repeat finds nothing and succeeds.
  assert sqlite.release_export(path:, owner: "move:op1") == Ok(Nil)
  assert lease_rows(path) == []
  assert sqlite.release_export(path:, owner: "move:op1") == Ok(Nil)
  let assert Ok(reopened) =
    sqlite.open(sqlite.config(path:, owner: "writer"), clock.fixed(at: 100_001))
  let assert Ok(Nil) = storage.close(reopened)
}

pub fn releasing_an_export_of_a_file_that_is_gone_is_nothing_to_do_test() {
  let path = fresh_path("export_release_absent")
  assert sqlite.release_export(path:, owner: "move:op1") == Ok(Nil)
  assert simplifile.is_file(path) == Ok(False)
}

// Selection happens in SQLite, before any register payload is decoded.
pub fn selected_registers_ignore_unrelated_corruption_test() {
  let path = fresh_path("register-selection")
  let assert Ok(store) =
    sqlite.open(sqlite.config(path:, owner: "w1"), clock.fixed(1000))
  let value = register.value(json.Int(42))
  let assert Ok(_) =
    storage.commit(
      store,
      Tx(
        writes: [
          SetRegister(register.OpState, "same:good", value),
          SetRegister(register.OpState, "same:bad", value),
        ],
        expected: [],
      ),
    )
  let assert Ok(conn) = sqlight.open(path)
  let assert Ok(_) =
    sqlight.query(
      "UPDATE registers SET value = ? WHERE key = ?",
      conn,
      [sqlight.blob(<<"bad":utf8>>), sqlight.text("same:bad")],
      decode.dynamic,
    )
  let assert Ok(found) =
    storage.get_registers(store, register.OpState, ["same:good"])
  assert dict.size(found) == 1
  let assert Ok(cell) = dict.get(found, "same:good")
  assert cell.value == value
  let assert Error(storage.CorruptRow(_)) =
    storage.get_registers(store, register.OpState, ["same:good", "same:bad"])
  assert sqlight.close(conn) == Ok(Nil)
  assert storage.close(store) == Ok(Nil)
}

// The IN lookup must use the composite namespace/key primary key.
pub fn register_batch_plan_uses_primary_key_test() {
  let path = fresh_path("register-batch-plan")
  let assert Ok(store) =
    sqlite.open(sqlite.config(path:, owner: "w1"), clock.fixed(1000))
  let assert Ok(conn) = sqlight.open(path)
  let #(statement, args) = register_query.selected(register.OpState, ["a", "b"])
  let assert Ok(lines) =
    sqlight.query("EXPLAIN QUERY PLAN " <> statement, conn, args, {
      use detail <- decode.field(3, decode.string)
      decode.success(detail)
    })
  let #(full_statement, full_args) =
    register_query.selected(register.OpState, list.repeat("a", 128))
  assert list.length(full_args) == 129
  assert list.length(string.split(full_statement, "?")) == 130
  assert list.length(string.split(full_statement, "SELECT")) == 2
  let plan = string.join(lines, "\n")
  assert string.contains(
    plan,
    "SEARCH registers USING INDEX sqlite_autoindex_registers_1",
  )
  assert !string.contains(plan, "SCAN registers")
  assert sqlight.close(conn) == Ok(Nil)
  assert storage.close(store) == Ok(Nil)
}

/// What a session used in all is read while a writer holds the lease, as of the last
/// commit, and another session's id is refused.
pub fn usage_at_reads_the_whole_total_under_a_held_lease_test() {
  let path = fresh_path("usage-at")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "usage-writer"),
      clock.fixed(at: 10_000),
    )
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 48))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
  let read = fn(session) { sqlite.usage_at(path:, session:) }
  assert read(session) |> result.map(fn(used) { used.input }) == Ok(0)

  let #(entry, ctx) = fixtures.message_entry(fixtures.new_ctx(), None, "a")
  let #(first, ctx) = fixtures.usage_row(ctx, Some(entry.id), 50)
  let #(second, _ctx) = fixtures.usage_row(ctx, Some(entry.id), 7)
  let commit = fn(writes) {
    let assert Ok(_) = storage.commit(store, Tx(writes:, expected: []))
      as "the rows are committed"
    Nil
  }
  commit([InsertEntry(entry), InsertUsage(first)])
  assert read(session) == Ok(first.usage)
  commit([InsertUsage(second)])
  assert read(session) |> result.map(fn(used) { used.input })
    == Ok(first.usage.input + second.usage.input)
  let assert Error(storage.BackendFault(_)) = read(foreign)
    as "another session's total is not this one's"
  let assert Ok(Nil) = storage.close(store)
}

/// A strand's branch is read from its own leaf while a writer holds the lease:
/// an entry on another branch is not in it, a cursor reads on from it, a strand
/// nobody started is empty, and another session's id is refused.
pub fn scan_strand_at_reads_one_strands_branch_under_a_held_lease_test() {
  let path = fresh_path("strand-at")
  let assert Ok(store) =
    sqlite.open(
      sqlite.config(path:, owner: "strand-writer"),
      clock.fixed(at: 10_000),
    )
  let #(session, generator) =
    ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 47))
  let #(foreign, _) = ids.mint_session(generator)
  let assert Ok(Nil) =
    sqlite.record_identity(
      store.handle,
      session_id: ids.session_id_to_string(session),
      parent_session_id: None,
    )
  let #(first, ctx) = fixtures.message_entry(fixtures.new_ctx(), None, "first")
  let #(aside, ctx) = fixtures.message_entry(ctx, Some(first.id), "aside")
  let #(second, _ctx) = fixtures.message_entry(ctx, Some(first.id), "second")
  let assert Ok(_) =
    storage.commit(
      store,
      Tx(
        writes: [
          InsertEntry(first),
          InsertEntry(aside),
          InsertEntry(second),
          SetRegister(
            register.StrandLeaf,
            "main",
            register.leaf_value(Some(second.id)),
          ),
        ],
        expected: [],
      ),
    )
  let read = fn(session, strand, before) {
    sqlite.scan_strand_at(path:, session:, strand:, before:, limit: 10)
    |> result.map(list.map(_, fn(entry) { entry.id }))
  }

  assert read(session, "main", None) == Ok([second.id, first.id])
  assert read(session, "main", Some(3)) == Ok([first.id])
  assert read(session, "helper", None) == Ok([])
  let assert Error(storage.BackendFault(_)) = read(foreign, "main", None)
  let assert Ok(Nil) = storage.close(store)
}
