//// The shared storage conformance suite (WP-T).
////
//// One suite, parameterized over a backend constructor, exercising the
//// full Part 1.2 contract: all-or-none atomicity, strictly increasing
//// seqs with legal gaps, write order within a transaction, the shared
//// entry/usage id namespace, register set/replace/delete semantics, the
//// CAS expectation matrix, placement-pattern reads, branch scans
//// (ordering, stops, filters, cursor paging), the branch-index
//// invariants of pi §2.6 (every tip's scan reproduces the exact ancestor
//// chain, stale branches stay valid), session-wide entry and usage
//// scans — including the non-positive-limit rule, where a limit of zero
//// or below returns no rows in every backend — stats-equals-ledger-sum
//// after every commit, and close semantics. A backend passes WP-B's exit
//// criteria only when `run` is green.
////
//// This module is test infrastructure: like a gleeunit test module its
//// failure mechanism is the `assert` keyword, which is why asserts
//// appear here despite living under `src` — the suite must be
//// importable by backend packages' own test mains as well as this
//// package's.
////
//// ## Flow
////
//// `run` → `atomicity_checks` → `seq_checks` → `register_checks` →
//// `cas_checks` → `branch_index_checks` → `close_checks`
////
//// 1. `run` is the only entry. It takes a `Backend` and runs twelve check
////    groups against fresh sessions, in the order the contract is built up, and
////    the first violated clause stops the run through the assert keyword.
//// 2. `atomicity_checks`, `seq_checks`, `write_order_checks` and
////    `duplicate_id_checks` cover the commit itself: all-or-none, strictly
////    increasing seqs, order within a transaction and the shared id namespace.
//// 3. `register_checks` and `cas_checks` cover the registers and the
////    compare-and-set expectation matrix.
//// 4. `placement_checks`, `branch_scan_checks` and `branch_index_checks` cover
////    reads: placement patterns, branch scans with `page_through`, and the
////    branch-index invariant that every tip's scan reproduces its ancestor chain.
//// 5. `entry_scan_checks` and `usage_scan_checks` cover the session-wide scans,
////    and `close_checks` ends with close semantics.
//// 6. Each group opens its own session through `Backend.open` and builds
////    fixtures from `new_ctx`, `mint` and `message`, so groups share no state.

import core/clock
import core/entry.{
  type Entry, type UsageRow, CompactionEntry, CustomEntry, MessageEntry,
  UsageRow,
}
import core/ids.{type EntryId}
import core/json
import core/message.{Usage, UsageCost, UserMessage, UserText}
import core/register
import core/tx.{
  type Tx, Corruption, DeleteRegister, Expect, Faulted, InsertEntry, InsertUsage,
  SetRegister, StaleExpectation, Tx,
}
import core/usage_evidence
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import storage/storage.{
  type SessionStats, type Storage, HandleClosed, SessionStats, UnknownEntry,
}

/// A backend under test: a display name and a constructor that opens a
/// fresh, empty session. The `tag` argument distinguishes the sessions a
/// single run opens (file-backed backends derive a distinct path per
/// tag).
pub type Backend(handle) {
  Backend(name: String, open: fn(String) -> Storage(handle))
}

/// Runs the complete suite against one backend. Panics (via `assert`) on
/// the first violated contract clause.
///
/// ## Examples
///
/// ```gleam
/// storage_suite.run(Backend(name: "memory", open: open_memory))
/// ```
///
pub fn run(backend: Backend(handle)) -> Nil {
  atomicity_checks(backend)
  seq_checks(backend)
  write_order_checks(backend)
  duplicate_id_checks(backend)
  register_checks(backend)
  register_batch_checks(backend)

  // Run CAS, placement, and branch verification suites.
  cas_checks(backend)
  placement_checks(backend)
  branch_scan_checks(backend)
  branch_index_checks(backend)

  // Run entry and usage scans, then verify clean shutdown.
  entry_scan_checks(backend)
  usage_scan_checks(backend)
  close_checks(backend)
  Nil
}

// --- fixtures ------------------------------------------------------------

type Ctx {
  Ctx(generator: ids.Generator)
}

fn new_ctx() -> Ctx {
  Ctx(generator: ids.generator(clock.stepping(from: 5000, by: 1), seed: 11))
}

fn mint(ctx: Ctx) -> #(EntryId, Ctx) {
  let #(id, generator) = ids.mint_entry(ctx.generator)
  #(id, Ctx(generator:))
}

/// Constructs a user MessageEntry fixture with minted ID.
fn message(ctx: Ctx, parent: Option(EntryId), text: String) -> #(Entry, Ctx) {
  let #(id, ctx) = mint(ctx)
  let entry =
    MessageEntry(
      id:,
      parent:,
      seq: 0,
      ts: 0,
      message: UserMessage(
        content: [UserText(text:, text_signature: None)],
        timestamp: 0,
        origin: None,
      ),
      terminate: False,
    )
  #(entry, ctx)
}

/// Constructs a CompactionEntry fixture with minted ID.
fn compaction(
  ctx: Ctx,
  parent: Option(EntryId),
  summary: String,
) -> #(Entry, Ctx) {
  let #(id, ctx) = mint(ctx)
  let entry =
    CompactionEntry(
      id:,
      parent:,
      seq: 0,
      ts: 0,
      summary:,
      retained_tail: [],
      tokens_before: 42,
      from_hook: False,
      usage: None,
    )
  #(entry, ctx)
}

/// Constructs a CustomEntry fixture with minted ID.
fn custom(
  ctx: Ctx,
  parent: Option(EntryId),
  custom_type: String,
) -> #(Entry, Ctx) {
  let #(id, ctx) = mint(ctx)
  #(CustomEntry(id:, parent:, seq: 0, ts: 0, custom_type:, data: None), ctx)
}

/// Builds an artificial Usage record with specified input tokens.
fn usage_of(input: Int) -> message.Usage {
  Usage(
    input:,
    output: 2,
    cache_read: 0,
    cache_write: 0,
    cache_write_1h: None,
    reasoning: None,
    total_tokens: input + 2,
    cost: UsageCost(
      input: 0.001,
      output: 0.001,
      cache_read: 0.0,
      cache_write: 0.0,
      total: 0.002,
    ),
    evidence: usage_evidence.priced_api(),
  )
}

/// Constructs a UsageRow fixture with minted ID.
fn usage(ctx: Ctx, entry_id: Option(EntryId), input: Int) -> #(UsageRow, Ctx) {
  let #(id, generator) = ids.mint_usage(ctx.generator)
  let row =
    UsageRow(
      id:,
      seq: 0,
      entry_id:,
      adjustment: False,
      usage: usage_of(input),
      details: Some(json.Object([#("kind", json.String("fixture"))])),
    )
  #(row, Ctx(generator:))
}

fn json_value(n: Int) -> register.RegisterValue {
  register.value(json.Int(n))
}

// --- the stats-checked commit helper -------------------------------------
//
// Every successful commit in the suite goes through here, which asserts
// the maintained stats projection equals the suite's independently
// computed ledger sum and message count — "after every commit", exactly
// as the spec demands.

/// Executes commit asserting verified stats match model expectation.
fn commit_ok(
  store: Storage(handle),
  model: SessionStats,
  tx: Tx,
) -> #(SessionStats, tx.CommitResult) {
  let assert Ok(result) = storage.commit(store, tx)
    as "conformance storage check"
  let model =
    list.fold(over: tx.writes, from: model, with: fn(model, write) {
      case write {
        InsertEntry(entry: MessageEntry(..)) ->
          SessionStats(..model, message_count: model.message_count + 1)
        InsertEntry(_) -> model
        InsertUsage(row:) ->
          SessionStats(
            ..model,
            usage: storage.add_usage(model.usage, row.usage),
          )
        SetRegister(..) | DeleteRegister(..) -> model
      }
    })
  let assert Ok(actual) = storage.stats(store) as "conformance storage check"
  assert actual == model
  #(model, result)
}

fn ids_of(entries: List(Entry)) -> List(EntryId) {
  list.map(entries, fn(entry) { entry.id })
}

fn scan_ids(store: Storage(handle), q: storage.BranchScan) -> List(EntryId) {
  let assert Ok(entries) = storage.scan_branch(store, q)
    as "conformance storage check"
  ids_of(entries)
}

// --- checks --------------------------------------------------------------

// Proves all-or-none: a transaction whose write list contains a
// corruption (a duplicate id, an unresolvable parent) leaves no trace at
// all — not the register before it, not the valid entry beside it, not
// even a consumed seq — and a clean commit afterward starts fresh.
/// Verifies all-or-nothing transaction atomicity on write errors.
fn atomicity_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("atomicity")
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")
  let #(b, ctx) = message(ctx, Some(a.id), "b")

  // A failing write mid-transaction applies nothing: the leading register
  // set, the leading valid entry, and the duplicate all vanish.
  let failing =
    Tx(
      writes: [
        SetRegister(register.StrandLeaf, "main", register.leaf_value(None)),
        InsertEntry(a),
        InsertEntry(a),
      ],
      expected: [],
    )
  let assert Error(Corruption(_)) = storage.commit(store, failing)
    as "conformance storage check"
  let assert Ok(None) = storage.get_register(store, register.StrandLeaf, "main")
    as "conformance storage check"
  let assert Ok(found) = storage.get_entries(store, [a.id])
    as "conformance storage check"
  assert dict.size(found) == 0
  let assert Ok(stats) = storage.stats(store) as "conformance storage check"
  assert stats == storage.empty_stats()

  // A missing parent poisons the whole transaction the same way.
  let #(stranger, _ctx) = mint(ctx)
  let orphaned =
    Tx(
      writes: [
        InsertEntry(a),
        InsertEntry(MessageEntry(
          id: b.id,
          parent: Some(stranger),
          seq: 0,
          ts: 0,
          message: UserMessage(
            content: [UserText(text: "b", text_signature: None)],
            timestamp: 0,
            origin: None,
          ),
          terminate: False,
        )),
      ],
      expected: [],
    )
  let assert Error(Corruption(_)) = storage.commit(store, orphaned)
    as "conformance storage check"
  let assert Ok(found) = storage.get_entries(store, [a.id])
    as "conformance storage check"
  assert dict.size(found) == 0

  // After the failures, a clean commit starts at seq 1: the failed
  // transactions left no trace here, not even consumed seqs.
  let #(_, result) =
    commit_ok(
      store,
      storage.empty_stats(),
      Tx(writes: [InsertEntry(a)], expected: []),
    )
  assert result.first_seq == 1
  let assert Ok(found) = storage.get_entries(store, [a.id])
    as "conformance storage check"
  assert dict.size(found) == 1
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves seqs are strictly increasing — within a transaction, across
// transactions, and on the stored rows themselves — while tolerating the
// gaps that interleaved register writes legitimately consume; an empty
// transaction is legal and assigns nothing.
/// Verifies strictly monotonic seq numbering across commits.
fn seq_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("seqs")
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")
  let #(b, ctx) = message(ctx, Some(a.id), "b")
  let #(c, _ctx) = message(ctx, Some(b.id), "c")

  // Interleave register writes so entry seqs are non-consecutive: gaps
  // are legal within and between transactions.
  let model = storage.empty_stats()
  let #(model, first) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          InsertEntry(a),
          SetRegister(register.OpState, "op", json_value(1)),
          InsertEntry(b),
        ],
        expected: [],
      ),
    )

  // Strictly increasing in write order, starting at first_seq; gaps are
  // legal, so only monotonicity is contractual.
  let assert [fs1, fs2, fs3] = first.seqs as "conformance storage check"
  assert fs1 == first.first_seq && fs1 < fs2 && fs2 < fs3
  let #(_, second) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          SetRegister(register.OpState, "op", json_value(2)),
          InsertEntry(c),
        ],
        expected: [],
      ),
    )

  // Strictly increasing across commits.
  let assert [s1, s2] = second.seqs as "conformance storage check"
  let assert Ok(first_last) = list.last(first.seqs)
    as "conformance storage check"
  assert s1 > first_last
  assert s2 > s1

  // The stored entries carry the assigned seqs, with gaps where the
  // interleaved register writes consumed seqs.
  let assert Ok(found) = storage.get_entries(store, [a.id, b.id, c.id])
    as "conformance storage check"
  let assert Ok(stored_a) = dict.get(found, a.id) as "conformance storage check"
  let assert Ok(stored_b) = dict.get(found, b.id) as "conformance storage check"
  let assert Ok(stored_c) = dict.get(found, c.id) as "conformance storage check"
  assert stored_a.seq < stored_b.seq
  assert stored_b.seq < stored_c.seq
  assert stored_b.seq - stored_a.seq >= 2
  assert stored_c.seq - stored_b.seq >= 2

  // An empty transaction is legal, applies nothing, and assigns nothing.
  let assert Ok(empty) = storage.commit(store, Tx(writes: [], expected: []))
    as "conformance storage check"
  assert empty.seqs == []
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves writes apply in list order within one transaction: a later
// entry may name an earlier one (still in the same write list) as its
// parent, and among repeated register writes to the same cell the last
// one standing decides both the value and the stamped seq.
/// Verifies entry scan and branch scan follow transaction write order.
fn write_order_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("write_order")
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")

  // An entry may name a parent created earlier in the same transaction.
  let #(b, _ctx) = message(ctx, Some(a.id), "b")
  let model = storage.empty_stats()
  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          InsertEntry(a),
          InsertEntry(b),
          // Set then delete: the delete wins.
          SetRegister(register.OpState, "gone", json_value(1)),
          DeleteRegister(register.OpState, "gone"),
          // Delete then set: the set wins and creates the cell fresh.
          DeleteRegister(register.OpState, "kept"),
          SetRegister(register.OpState, "kept", json_value(2)),
          // Two sets: the later one wins and stamps the later seq.
          SetRegister(register.OpState, "twice", json_value(3)),
          SetRegister(register.OpState, "twice", json_value(4)),
        ],
        expected: [],
      ),
    )
  let assert Ok(found) = storage.get_entries(store, [b.id])
    as "conformance storage check"
  let assert Ok(stored_b) = dict.get(found, b.id) as "conformance storage check"
  assert stored_b.parent == Some(a.id)

  // Ensure registers reflect correct deletion, retention, and update order.
  let assert Ok(None) = storage.get_register(store, register.OpState, "gone")
    as "conformance storage check"
  let assert Ok(Some(kept)) =
    storage.get_register(store, register.OpState, "kept")
    as "conformance storage check"
  assert kept.value == json_value(2)
  let assert Ok(Some(twice)) =
    storage.get_register(store, register.OpState, "twice")
    as "conformance storage check"
  assert twice.value == json_value(4)

  // The surviving "twice" cell was stamped by the later of its two sets.
  assert twice.seq > kept.seq
  let _ = model
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves the id namespace is a single shared space: inserting an entry
// or usage row under an id already in use is corruption, never a silent
// update, whether the collision is same-kind or a usage row minted under
// what is really an entry id.
/// Verifies duplicate entry insertion refusal without corrupting store.
fn duplicate_id_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("duplicate_ids")
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")
  let #(row, ctx) = usage(ctx, Some(a.id), 10)
  let model = storage.empty_stats()
  let #(_, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [InsertEntry(a), InsertUsage(row)], expected: []),
    )

  // Entry under an existing entry id: corruption, not an update.
  let assert Error(Corruption(_)) =
    storage.commit(store, Tx(writes: [InsertEntry(a)], expected: []))
    as "conformance storage check"

  // Usage under an existing usage id.
  let assert Error(Corruption(_)) =
    storage.commit(store, Tx(writes: [InsertUsage(row)], expected: []))
    as "conformance storage check"

  // The id namespace is shared: a usage row under an entry id is
  // corruption too.
  let #(cross, _ctx) = usage(ctx, None, 5)
  let assert Ok(entry_id_as_usage) =
    ids.parse_usage_id(ids.entry_id_to_string(a.id))
    as "conformance storage check"
  let assert Error(Corruption(_)) =
    storage.commit(
      store,
      Tx(
        writes: [InsertUsage(UsageRow(..cross, id: entry_id_as_usage))],
        expected: [],
      ),
    )
    as "conformance storage check"
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Both actors must answer exactly the selected cells from one read.
/// Verifies the bounded register read contract across both storage backends.
fn register_batch_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("register-batch")
  let keys =
    int.range(1, 129, [], fn(keys, n) { [int.to_string(n), ..keys] })
    |> list.reverse
  let writes =
    list.map(keys, fn(key) { SetRegister(register.OpState, key, json_value(1)) })
  let assert Ok(committed) = storage.commit(store, Tx(writes:, expected: []))
    as "batch fixture commits"

  // Empty and single-key reads establish the basic contract.
  let assert Ok(empty) = storage.get_registers(store, register.OpState, [])
    as "empty read succeeds"
  assert dict.size(empty) == 0
  let assert Ok(one) = storage.get_registers(store, register.OpState, ["1"])
    as "single read succeeds"
  let assert Ok(cell) = dict.get(one, "1") as "the selected cell exists"
  assert cell.seq == committed.first_seq

  // Compare every selected value and sequence against point reads.
  let assert Ok(all) = storage.get_registers(store, register.OpState, keys)
    as "maximum read succeeds"
  let point_reads =
    list.fold(keys, dict.new(), fn(found, key) {
      let assert Ok(Some(value)) =
        storage.get_register(store, register.OpState, key)
        as "point read exists"
      dict.insert(found, key, value)
    })
  assert all == point_reads
  assert dict.size(all) == 128

  // Input order and duplicates cannot alter the selected dictionary.
  let assert Ok(reversed) =
    storage.get_registers(store, register.OpState, list.reverse(keys))
    as "reversed read succeeds"
  assert all == reversed
  let repeated = list.map(keys, fn(_) { "1" })
  let assert Ok(single) =
    storage.get_registers(store, register.OpState, repeated)
    as "duplicate read succeeds"
  assert dict.size(single) == 1
  assert storage.get_registers(store, register.OpState, ["1", ..repeated])
    == Error(storage.RegisterReadLimitExceeded(limit: 128))

  // Namespace isolation and subsequent writes remain visible.
  let assert Ok(missing) =
    storage.get_registers(store, register.OpMeta, ["1", "absent"])
    as "other namespace is empty"
  assert dict.size(missing) == 0
  let assert Ok(updated) =
    storage.commit(
      store,
      Tx(
        writes: [
          SetRegister(register.OpState, "1", json_value(2)),
          DeleteRegister(register.OpState, "2"),
        ],
        expected: [],
      ),
    )
    as "update and deletion commit"

  let assert Ok(changed) =
    storage.get_registers(store, register.OpState, ["1", "2", "missing"])
    as "updated read succeeds"
  let assert Ok(cell) = dict.get(changed, "1") as "updated cell exists"
  assert cell.seq == updated.first_seq
  assert cell.value == json_value(2)
  assert dict.size(changed) == 1

  // Validation precedes closed-handle admission.
  assert storage.close(store) == Ok(Nil)
  assert storage.get_registers(store, register.OpState, [])
    == Error(storage.HandleClosed)
  assert storage.get_registers(store, register.OpState, ["1", ..repeated])
    == Error(storage.RegisterReadLimitExceeded(limit: 128))
}

// Proves register lifecycle (set, replace, delete, delete-absent as a
// no-op, recreate as a fresh cell with a fresh seq) and `list_registers`
// ordering: key-ascending, prefix-filtered, namespace-scoped, and safe
// against keys containing SQL LIKE metacharacters.
/// Verifies isolated register namespaces and key operations.
fn register_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("registers")
  let model = storage.empty_stats()

  // Set, replace, delete, delete-absent, recreate.
  let #(model, first) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.StrandConfig, "main", json_value(1))],
        expected: [],
      ),
    )
  let assert Ok(Some(cell)) =
    storage.get_register(store, register.StrandConfig, "main")
    as "conformance storage check"
  assert cell.value == json_value(1) && cell.seq == first.first_seq

  // Replace cell value and verify sequence monotonic advance.
  let #(model, second) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.StrandConfig, "main", json_value(2))],
        expected: [],
      ),
    )
  let assert Ok(Some(cell)) =
    storage.get_register(store, register.StrandConfig, "main")
    as "conformance storage check"
  assert cell.value == json_value(2) && cell.seq == second.first_seq

  // Delete registered cell and verify removal.
  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [DeleteRegister(register.StrandConfig, "main")], expected: []),
    )
  let assert Ok(None) =
    storage.get_register(store, register.StrandConfig, "main")
    as "conformance storage check"

  // Deleting an absent cell is a no-op, and the commit still succeeds.
  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [DeleteRegister(register.StrandConfig, "main")], expected: []),
    )

  // Recreation after deletion is a fresh cell.
  let #(model, third) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.StrandConfig, "main", json_value(3))],
        expected: [],
      ),
    )
  let assert Ok(Some(cell)) =
    storage.get_register(store, register.StrandConfig, "main")
    as "conformance storage check"
  assert cell.value == json_value(3) && cell.seq == third.first_seq

  // list_registers: key-ascending, prefix-filtered, namespace-scoped —
  // including keys containing LIKE metacharacters.

  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          SetRegister(register.OpToolArgs, "op1:step1:0", json_value(1)),
          SetRegister(register.OpToolArgs, "op1:step1:1", json_value(2)),
          SetRegister(register.OpToolArgs, "op1:step2:0", json_value(3)),
          SetRegister(register.OpToolArgs, "op2:step1:0", json_value(4)),
          SetRegister(register.OpToolArgs, "op1%weird_key", json_value(5)),
          SetRegister(register.OpMeta, "op1:step1:0", json_value(6)),
        ],
        expected: [],
      ),
    )
  let assert Ok(all) = storage.list_registers(store, register.OpToolArgs, None)
    as "conformance storage check"
  assert list.map(all, fn(pair) { pair.0 })
    == [
      "op1%weird_key",
      "op1:step1:0",
      "op1:step1:1",
      "op1:step2:0",
      "op2:step1:0",
    ]

  // Verify prefix matching on hierarchical register keys.
  let assert Ok(op1) =
    storage.list_registers(store, register.OpToolArgs, Some("op1:"))
    as "conformance storage check"
  assert list.map(op1, fn(pair) { pair.0 })
    == ["op1:step1:0", "op1:step1:1", "op1:step2:0"]

  // Verify exact prefix matching with LIKE special characters.
  let assert Ok(weird) =
    storage.list_registers(store, register.OpToolArgs, Some("op1%"))
    as "conformance storage check"
  assert list.map(weird, fn(pair) { pair.0 }) == ["op1%weird_key"]
  let assert Ok(none) =
    storage.list_registers(store, register.OpToolArgs, Some("op3"))
    as "conformance storage check"
  assert none == []

  register_prefix_checks(store, model)
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves a key prefix is compared exactly: by byte, with no case folding, no
// pattern characters and no early stop at a NUL. Callers delete what a prefix
// lists, so a neighbour that merely resembles the prefix must stay out of it.
/// Verifies prefix listings against keys that nearly match.
fn register_prefix_checks(store: Storage(handle), model: SessionStats) -> Nil {
  let combining = "\u{0301}"
  let keys = [
    "mark/Poll/1",
    "mark/poll",
    "mark/poll/1",
    "mark/poll/2",
    "mark/poll0",
    "nul\u{0000}a",
    "nul\u{0000}b",
    "pct%" <> combining <> "/1",
    "pctx" <> combining <> "/1",
    "top\u{10ffff}/1",
    "tor",
  ]
  let writes =
    list.map(keys, fn(key) {
      SetRegister(register.FactCustom, key, json_value(1))
    })
  let #(_, _) = commit_ok(store, model, Tx(writes:, expected: []))
  let listed = fn(prefix) {
    let assert Ok(cells) =
      storage.list_registers(store, register.FactCustom, Some(prefix))
      as "conformance storage check"
    list.map(cells, fn(pair) { pair.0 })
  }

  // A key that differs only in case, or that continues past the separator, is
  // a different key.
  assert listed("mark/poll/") == ["mark/poll/1", "mark/poll/2"]
  assert listed("mark/Poll/") == ["mark/Poll/1"]
  assert listed("MARK/") == []

  // The whole prefix counts, whatever characters it holds.
  assert listed("nul\u{0000}a") == ["nul\u{0000}a"]
  assert listed("pct%" <> combining) == ["pct%" <> combining <> "/1"]
  assert listed("top\u{10ffff}") == ["top\u{10ffff}/1"]

  // The empty prefix selects the namespace.
  assert listed("") == keys
}

// Proves the CAS expectation matrix: expect-absent passes on an absent
// cell and fails on a present one, expect-some passes on a matching seq
// and fails on a stale or missing one, several expectations on one
// commit all must hold, and a deleted cell satisfies expect-absent again
// — a failed expectation applies nothing.
/// Verifies compare-and-swap register expectations on commit.
fn cas_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("cas")
  let model = storage.empty_stats()

  // Expect-absent on an absent cell: passes.
  let #(model, first) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.OpState, "op", json_value(1))],
        expected: [
          Expect(register.OpState, "op", None),
        ],
      ),
    )

  // Expect-absent on an existing cell: stale, nothing applied.
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")
  let failing_none =
    Tx(writes: [InsertEntry(a)], expected: [
      Expect(register.OpState, "op", None),
    ])
  let assert Error(StaleExpectation(failed)) =
    storage.commit(store, failing_none)
    as "conformance storage check"
  assert failed == Expect(register.OpState, "op", None)

  // Verify that failed CAS transactions do not persist staged entries.
  let assert Ok(found) = storage.get_entries(store, [a.id])
    as "conformance storage check"
  assert dict.size(found) == 0

  // Matching seq: passes.
  let #(model, second) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.OpState, "op", json_value(2))],
        expected: [
          Expect(register.OpState, "op", Some(first.first_seq)),
        ],
      ),
    )

  // Stale seq (the cell moved on): fails, nothing applied.
  let stale =
    Tx(writes: [SetRegister(register.OpState, "op", json_value(9))], expected: [
      Expect(register.OpState, "op", Some(first.first_seq)),
    ])
  let assert Error(StaleExpectation(_)) = storage.commit(store, stale)
    as "conformance storage check"
  let assert Ok(Some(cell)) =
    storage.get_register(store, register.OpState, "op")
    as "conformance storage check"
  assert cell.value == json_value(2)

  // Expect-some on an absent cell: fails.
  let absent =
    Tx(writes: [], expected: [Expect(register.OpState, "missing", Some(1))])
  let assert Error(StaleExpectation(_)) = storage.commit(store, absent)
    as "conformance storage check"

  // Several expectations, all holding, guard one commit.
  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [DeleteRegister(register.OpState, "op")], expected: [
        Expect(register.OpState, "op", Some(second.first_seq)),
        Expect(register.OpState, "missing", None),
      ]),
    )

  // A deleted cell satisfies expect-absent again.
  let #(_, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [], expected: [Expect(register.OpState, "op", None)]),
    )
  let _ = ctx
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

/// Verifies mutually exclusive pending registers and placed entries.
fn placement_checks(backend: Backend(handle)) -> Nil {
  // The pi §2.2 placement pattern: content staged in a PendingEntry
  // register, then one transaction inserts the complete entry, deletes
  // the pending value, and moves the leaf — CAS-guarded end to end.
  let store = backend.open("placement")
  let ctx = new_ctx()
  let #(root, ctx) = message(ctx, None, "root")
  let model = storage.empty_stats()
  let #(model, _) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          InsertEntry(root),
          SetRegister(
            register.StrandLeaf,
            "main",
            register.leaf_value(Some(root.id)),
          ),
        ],
        expected: [],
      ),
    )

  let #(queued, _ctx) = message(ctx, Some(root.id), "queued")
  let queued_key = ids.entry_id_to_string(queued.id)
  let payload = register.value(json.String("staged message payload"))
  let #(model, staged) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [SetRegister(register.PendingEntry, queued_key, payload)],
        expected: [Expect(register.PendingEntry, queued_key, None)],
      ),
    )

  // Until placement, exactly the pending value exists.
  let assert Ok(Some(pending)) =
    storage.get_register(store, register.PendingEntry, queued_key)
    as "conformance storage check"
  assert pending.value == payload
  let assert Ok(found) = storage.get_entries(store, [queued.id])
    as "conformance storage check"
  assert dict.size(found) == 0

  let #(_, _) =
    commit_ok(
      store,
      model,
      Tx(
        writes: [
          InsertEntry(queued),
          DeleteRegister(register.PendingEntry, queued_key),
          SetRegister(
            register.StrandLeaf,
            "main",
            register.leaf_value(Some(queued.id)),
          ),
        ],
        expected: [
          Expect(register.PendingEntry, queued_key, Some(staged.first_seq)),
        ],
      ),
    )
  // After placement, exactly the entry exists.

  let assert Ok(None) =
    storage.get_register(store, register.PendingEntry, queued_key)
    as "conformance storage check"
  let assert Ok(listed) =
    storage.list_registers(store, register.PendingEntry, None)
    as "conformance storage check"
  assert listed == []

  // Ensure entry and strand leaf pointers were updated atomically.
  let assert Ok(found) = storage.get_entries(store, [queued.id])
    as "conformance storage check"
  assert dict.size(found) == 1
  let assert Ok(Some(leaf)) =
    storage.get_register(store, register.StrandLeaf, "main")
    as "conformance storage check"
  assert register.read_leaf(leaf.value) == Ok(Some(queued.id))
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves the branch scan's query surface on one fixed chain: ordering in
// both directions, the kind/custom-type/id stop rules and their
// interaction with the cursor, kind and custom-type filters, the
// clamped-non-positive-limit rule, cursor paging reproducing a full
// scan, and an unknown start entry surfacing as `UnknownEntry`.
/// Verifies branch scan traversal semantics across forks and checkpoints.
fn branch_scan_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("branch_scan")
  let ctx = new_ctx()
  let #(m1, ctx) = message(ctx, None, "m1")
  let #(m2, ctx) = message(ctx, Some(m1.id), "m2")
  let #(c3, ctx) = compaction(ctx, Some(m2.id), "sum")
  let #(x4, ctx) = custom(ctx, Some(c3.id), "note")
  let #(m5, ctx) = message(ctx, Some(x4.id), "m5")
  let #(m6, ctx) = message(ctx, Some(m5.id), "m6")

  // Define chain and initialize stats tracking for branch scan checks.
  let chain = [m1, m2, c3, x4, m5, m6]
  let model = storage.empty_stats()

  // Commit one per transaction with register noise between, so entry
  // seqs carry gaps the scans must tolerate.
  let #(_, _) =
    list.fold(over: chain, from: #(model, 0), with: fn(step, entry) {
      let #(model, n) = step
      let #(model, _) =
        commit_ok(
          store,
          model,
          Tx(
            writes: [
              SetRegister(register.OpState, "noise", json_value(n)),
              InsertEntry(entry),
            ],
            expected: [],
          ),
        )
      #(model, n + 1)
    })

  let newest = storage.branch_scan(from: m6.id)

  // Full path, newest first.
  assert scan_ids(store, newest) == [m6.id, m5.id, x4.id, c3.id, m2.id, m1.id]

  // Oldest first.
  assert scan_ids(store, newest |> storage.branch_order(storage.OldestFirst))
    == [m1.id, m2.id, c3.id, x4.id, m5.id, m6.id]

  // Stop at the compaction, inclusive.
  assert scan_ids(
      store,
      newest |> storage.branch_stop_at_kind(storage.Compaction),
    )
    == [m6.id, m5.id, x4.id, c3.id]

  // Stop at an id.
  assert scan_ids(store, newest |> storage.branch_stop_at_id(x4.id))
    == [m6.id, m5.id, x4.id]

  // Kind filter.
  assert scan_ids(store, newest |> storage.branch_kind(storage.Message))
    == [m6.id, m5.id, m2.id, m1.id]

  // Custom-type filter.
  assert scan_ids(store, newest |> storage.branch_custom_type("note"))
    == [x4.id]

  // Kind filter combined with a limit: the limit counts surviving rows.
  assert scan_ids(
      store,
      newest |> storage.branch_kind(storage.Message) |> storage.branch_limit(3),
    )
    == [m6.id, m5.id, m2.id]

  // A scan from mid-path sees only its ancestors.
  assert scan_ids(store, storage.branch_scan(from: m2.id)) == [m2.id, m1.id]

  // Limit.
  assert scan_ids(store, newest |> storage.branch_limit(2)) == [m6.id, m5.id]

  // A zero or negative limit returns no rows — never "no limit". Callers
  // compute limits like `budget - consumed`, so a negative result must
  // mean "nothing left".
  assert scan_ids(store, newest |> storage.branch_limit(0)) == []
  assert scan_ids(store, newest |> storage.branch_limit(-1)) == []
  assert scan_ids(store, newest |> storage.branch_limit(-100)) == []

  // Cursor paging: page size two until exhaustion reproduces the full
  // scan, both directions.
  assert page_through(store, newest, 2)
    == [m6.id, m5.id, x4.id, c3.id, m2.id, m1.id]
  assert page_through(
      store,
      newest |> storage.branch_order(storage.OldestFirst),
      2,
    )
    == [m1.id, m2.id, c3.id, x4.id, m5.id, m6.id]

  // Sparse matches still advance by the last fetched matching sequence.
  assert page_through(store, newest |> storage.branch_kind(storage.Message), 2)
    == [m6.id, m5.id, m2.id, m1.id]
  assert page_through(
      store,
      newest
        |> storage.branch_kind(storage.Message)
        |> storage.branch_order(storage.OldestFirst),
      2,
    )
    == [m1.id, m2.id, m5.id, m6.id]

  // A stop kind with no match on the path scans through to the root.
  assert scan_ids(
      store,
      newest |> storage.branch_stop_at_kind(storage.BranchSummary),
    )
    == [m6.id, m5.id, x4.id, c3.id, m2.id, m1.id]

  // A stop id that is not on this path never fires: commit a divergent
  // sibling and stop at it from the main tip.
  let #(d3, _ctx) = message(ctx, Some(m2.id), "d3")
  let assert Ok(_) =
    storage.commit(store, Tx(writes: [InsertEntry(d3)], expected: []))
    as "conformance storage check"
  assert scan_ids(store, newest |> storage.branch_stop_at_id(d3.id))
    == [m6.id, m5.id, x4.id, c3.id, m2.id, m1.id]

  // The stop applies before the cursor: with the cursor below the
  // compaction stop, only rows between them emit ...
  let assert Ok(found) = storage.get_entries(store, [m5.id, c3.id])
    as "conformance storage check"
  let assert Ok(stored_m5) = dict.get(found, m5.id)
    as "conformance storage check"
  let assert Ok(stored_c3) = dict.get(found, c3.id)
    as "conformance storage check"

  // Stop resolution precedes kind filtering, even when the stop itself is
  // excluded. The exclusive cursor and limit then apply to surviving rows.
  assert scan_ids(
      store,
      newest
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_limit(3),
    )
    == [m6.id, m5.id]
  assert scan_ids(
      store,
      newest
        |> storage.branch_order(storage.OldestFirst)
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_limit(3),
    )
    == [m1.id, m2.id]
  assert scan_ids(
      store,
      newest
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_cursor(stored_c3.seq)
        |> storage.branch_limit(1),
    )
    == []
  assert scan_ids(
      store,
      newest
        |> storage.branch_order(storage.OldestFirst)
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_cursor(stored_c3.seq)
        |> storage.branch_limit(1),
    )
    == []
  assert scan_ids(
      store,
      newest
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_cursor(stored_m5.seq),
    )
    == [x4.id, c3.id]

  // ... and with the cursor below a higher stop, nothing emits at all —
  // the scan never continues past its stop to reach the cursor window.
  assert scan_ids(
      store,
      newest
        |> storage.branch_stop_at_kind(storage.Custom)
        |> storage.branch_cursor(stored_c3.seq),
    )
    == []

  // Unknown start.
  let #(stranger, _) = mint(new_ctx() |> skip_mints(50))
  let assert Error(UnknownEntry(_)) =
    storage.scan_branch(store, storage.branch_scan(from: stranger))
    as "conformance storage check"
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

/// Advances the entry ID generator by n mint cycles.
fn skip_mints(ctx: Ctx, n: Int) -> Ctx {
  // Stop once all requested mint cycles have been skipped.
  case n <= 0 {
    True -> ctx
    False -> {
      let #(_, ctx) = mint(ctx)
      skip_mints(ctx, n - 1)
    }
  }
}

// Pages a branch scan with the given page size until an empty page,
// concatenating the pages.
/// Scans an entire branch by paging through it sequentially.
fn page_through(
  store: Storage(handle),
  q: storage.BranchScan,
  page: Int,
) -> List(EntryId) {
  page_through_loop(store, q, page, None, [])
}

/// Recursive helper accumulating entry IDs across scan pages.
fn page_through_loop(
  store: Storage(handle),
  q: storage.BranchScan,
  page: Int,
  cursor: Option(Int),
  accumulator: List(EntryId),
) -> List(EntryId) {
  // Apply pagination cursor if present from previous page.
  let paged = case cursor {
    Some(seq) -> q |> storage.branch_limit(page) |> storage.branch_cursor(seq)
    None -> q |> storage.branch_limit(page)
  }

  let assert Ok(entries) = storage.scan_branch(store, paged)
    as "conformance storage check"

  // Check if scan page is empty or continue accumulating.
  case entries {
    [] -> list.reverse(accumulator)
    _ -> {
      let assert Ok(last) = list.last(entries) as "conformance storage check"
      page_through_loop(
        store,
        q,
        page,
        Some(last.seq),
        list.reverse(ids_of(entries)) |> list.append(accumulator),
      )
    }
  }
}

/// Verifies tree branch index resolution across complex fork histories.
fn branch_index_checks(backend: Backend(handle)) -> Nil {
  // A branching torture script. After every commit, every entry ever
  // written must scan to exactly its model root path (pi §2.6: chains
  // yield the exact root path with no gaps or duplicates; stale branches
  // remain valid cache history), which the suite tracks independently by
  // parent pointers.
  let store = backend.open("branch_index")
  let ctx = new_ctx()

  // Main: e1 - e2 - e3(compaction) - e4 - e5
  let #(e1, ctx) = message(ctx, None, "e1")
  let #(e2, ctx) = message(ctx, Some(e1.id), "e2")
  let #(e3, ctx) = compaction(ctx, Some(e2.id), "checkpoint")
  let #(e4, ctx) = message(ctx, Some(e3.id), "e4")
  let #(e5, ctx) = message(ctx, Some(e4.id), "e5")

  // Divergence with no compaction below: full-copy segment.
  let #(f3, ctx) = message(ctx, Some(e2.id), "f3")
  let #(f4, ctx) = message(ctx, Some(f3.id), "f4")

  // Main continues after the divergence.
  let #(e6, ctx) = message(ctx, Some(e5.id), "e6")

  // Divergence above the compaction: compaction-bounded segment.
  let #(g5, ctx) = message(ctx, Some(e4.id), "g5")
  let #(g6, ctx) = message(ctx, Some(g5.id), "g6")

  // Divergence from the compaction entry itself.
  let #(h4, ctx) = message(ctx, Some(e3.id), "h4")

  // Divergence from a segment whose own rows hold no compaction: the
  // newest-compaction search must walk the base chain (mandatory rule 2).
  let #(i7, ctx) = message(ctx, Some(g6.id), "i7")

  // Divergence from an entry physically inside an older segment (e5 sits
  // in main's segment while newer tips moved on): the resolved cover
  // must itself contain the anchor in its logical range (mandatory rule 1).
  let #(j6, ctx) = message(ctx, Some(e5.id), "j6")

  // A second compaction on a branch, then a divergence below it.
  let #(k7, ctx) = compaction(ctx, Some(g6.id), "branch checkpoint")
  let #(k8, ctx) = message(ctx, Some(k7.id), "k8")
  let #(l8, _ctx) = message(ctx, Some(k7.id), "l8")

  let script = [
    [e1, e2],
    [e3],
    [e4, e5],
    [f3],
    [f4],
    [e6],
    [g5],
    [g6],
    [h4],
    [i7],
    [j6],
    [k7, k8],
    [l8],
  ]
  let all = [e1, e2, e3, e4, e5, f3, f4, e6, g5, g6, h4, i7, j6, k7, k8, l8]

  // The model: parent pointers by id.
  let parents =
    list.fold(over: all, from: dict.new(), with: fn(parents, entry) {
      dict.insert(parents, entry.id, entry.parent)
    })

  let committed =
    list.fold(
      over: script,
      from: #(storage.empty_stats(), []),
      with: fn(step, batch) {
        let #(model, committed) = step
        let #(model, _) =
          commit_ok(
            store,
            model,
            Tx(writes: list.map(batch, InsertEntry), expected: []),
          )
        let committed = list.append(committed, batch)

        // Every committed entry scans to its exact model root path, after
        // every commit.
        list.each(committed, fn(entry) {
          let expected = model_path(parents, entry.id, [])
          assert scan_ids(
              store,
              storage.branch_scan(from: entry.id)
                |> storage.branch_order(storage.OldestFirst),
            )
            == expected
        })
        #(model, committed)
      },
    )
  let _ = committed

  // Context-projection shape: newest first, stop at first compaction —
  // never reads past its checkpoint even across branch segments.
  assert scan_ids(
      store,
      storage.branch_scan(from: l8.id)
        |> storage.branch_stop_at_kind(storage.Compaction),
    )
    == [l8.id, k7.id]
  assert scan_ids(
      store,
      storage.branch_scan(from: i7.id)
        |> storage.branch_stop_at_kind(storage.Compaction),
    )
    == [i7.id, g6.id, g5.id, e4.id, e3.id]
  assert scan_ids(
      store,
      storage.branch_scan(from: f4.id)
        |> storage.branch_stop_at_kind(storage.Compaction),
    )
    == [f4.id, f3.id, e2.id, e1.id]
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

/// Computes expected branch entry path by following parent links.
fn model_path(
  parents: Dict(EntryId, Option(EntryId)),
  id: EntryId,
  accumulator: List(EntryId),
) -> List(EntryId) {
  let accumulator = [id, ..accumulator]

  // Traverse parent pointer until root is reached.
  case dict.get(parents, id) {
    Ok(Some(parent)) -> model_path(parents, parent, accumulator)
    Ok(None) -> accumulator
    Error(Nil) -> accumulator
  }
}

// Proves the session-wide entry scan: ordering both directions, the
// kind and custom-type filters, the seq-range window, and the
// non-positive-limit rule — SQLite's own `LIMIT -1` means unlimited, so
// this guards against a backend that forwards the raw value instead of
// clamping it.
/// Verifies session-wide entry scan filters and pagination limits.
fn entry_scan_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("entry_scan")
  let ctx = new_ctx()
  let #(m1, ctx) = message(ctx, None, "m1")
  let #(c2, ctx) = compaction(ctx, Some(m1.id), "sum")
  let #(x3, ctx) = custom(ctx, Some(c2.id), "note")
  let #(x4, ctx) = custom(ctx, Some(x3.id), "other")
  let #(m5, _ctx) = message(ctx, Some(x4.id), "m5")
  let #(_, _) =
    commit_ok(
      store,
      storage.empty_stats(),
      Tx(
        writes: [
          InsertEntry(m1),
          InsertEntry(c2),
          InsertEntry(x3),
          InsertEntry(x4),
          InsertEntry(m5),
        ],
        expected: [],
      ),
    )

  // Verify full-scan retrieval and descending order behavior.
  let assert Ok(all) = storage.scan_entries(store, storage.entry_scan())
    as "conformance storage check"
  assert ids_of(all) == [m1.id, c2.id, x3.id, x4.id, m5.id]
  let assert Ok(descending) =
    storage.scan_entries(
      store,
      storage.entry_scan() |> storage.entry_order(storage.NewestFirst),
    )
    as "conformance storage check"
  assert ids_of(descending) == list.reverse(ids_of(all))

  // Verify filtering entries by kind and custom type tag.
  let assert Ok(messages) =
    storage.scan_entries(
      store,
      storage.entry_scan() |> storage.entry_kind(storage.Message),
    )
    as "conformance storage check"
  assert ids_of(messages) == [m1.id, m5.id]
  let assert Ok(notes) =
    storage.scan_entries(
      store,
      storage.entry_scan() |> storage.entry_custom_type("note"),
    )
    as "conformance storage check"
  assert ids_of(notes) == [x3.id]
  let assert Ok(window) =
    storage.scan_entries(
      store,
      storage.entry_scan() |> storage.entry_seq_range(Some(2), Some(4)),
    )
    as "conformance storage check"
  assert ids_of(window) == [c2.id, x3.id, x4.id]

  // Verify positive limit constraints on returned results.
  let assert Ok(limited) =
    storage.scan_entries(store, storage.entry_scan() |> storage.entry_limit(2))
    as "conformance storage check"
  assert ids_of(limited) == [m1.id, c2.id]

  // A zero or negative limit returns no rows — never "no limit". SQLite's
  // own `LIMIT -1` means unlimited, so an unclamped backend would return
  // every row here while another returns none: a silent divergence.
  let assert Ok(zero) =
    storage.scan_entries(store, storage.entry_scan() |> storage.entry_limit(0))
    as "conformance storage check"
  assert zero == []
  let assert Ok(negative) =
    storage.scan_entries(store, storage.entry_scan() |> storage.entry_limit(-1))
    as "conformance storage check"
  assert negative == []
  let assert Ok(very_negative) =
    storage.scan_entries(
      store,
      storage.entry_scan()
        |> storage.entry_kind(storage.Message)
        |> storage.entry_limit(-100),
    )
    as "conformance storage check"
  assert very_negative == []

  // The heads read is the same query projected to id, parent and seq, so
  // it must agree with the full read on every shape above, in rows and in
  // order. The expected heads are also written out for the unfiltered scan,
  // so two backends wrong in the same way (a swapped parent, say) cannot
  // pass by agreeing with each other.
  let assert Ok(all_heads) =
    storage.scan_entry_heads(store, storage.entry_scan())
    as "conformance storage check"
  assert all_heads
    == [
      storage.EntryHead(id: m1.id, parent: None, seq: 1),
      storage.EntryHead(id: c2.id, parent: Some(m1.id), seq: 2),
      storage.EntryHead(id: x3.id, parent: Some(c2.id), seq: 3),
      storage.EntryHead(id: x4.id, parent: Some(x3.id), seq: 4),
      storage.EntryHead(id: m5.id, parent: Some(x4.id), seq: 5),
    ]
  list.each(entry_scan_shapes(), fn(q) {
    let assert Ok(full) = storage.scan_entries(store, q)
      as "conformance storage check"
    let assert Ok(heads) = storage.scan_entry_heads(store, q)
      as "conformance storage check"
    assert heads == list.map(full, storage.entry_head_of)
  })
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Every query shape `entry_scan_checks` exercises on `scan_entries`, plus
// combinations of its filters, so the heads read is held to each of them.
/// Enumerates distinct entry scan query filter combinations.
fn entry_scan_shapes() -> List(storage.EntryScan) {
  let base = storage.entry_scan()
  [
    base,
    base |> storage.entry_order(storage.NewestFirst),
    base |> storage.entry_kind(storage.Message),
    base |> storage.entry_custom_type("note"),
    base |> storage.entry_seq_range(Some(2), Some(4)),
    base |> storage.entry_seq_range(Some(4), None),
    base |> storage.entry_seq_range(None, Some(2)),
    base |> storage.entry_seq_range(Some(9), None),
    base |> storage.entry_limit(2),
    base |> storage.entry_limit(0),
    base |> storage.entry_limit(-1),
    base |> storage.entry_kind(storage.Message) |> storage.entry_limit(-100),
    base
      |> storage.entry_kind(storage.Custom)
      |> storage.entry_order(storage.NewestFirst)
      |> storage.entry_limit(1),
    base
      |> storage.entry_custom_type("other")
      |> storage.entry_seq_range(Some(1), Some(5)),
    base
      |> storage.entry_order(storage.NewestFirst)
      |> storage.entry_seq_range(Some(2), None)
      |> storage.entry_limit(3),
  ]
}

// Proves the usage-ledger scan: row shape (entry-attributed vs.
// standalone, the adjustment flag), ordering and limiting, the
// catch-up-by-seq window a projection resumes from, and the
// non-positive-limit rule.
/// Verifies usage scan ordering, filtering, and sequence bounds.
fn usage_scan_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("usage_scan")
  let ctx = new_ctx()
  let #(a, ctx) = message(ctx, None, "a")
  let #(u1, ctx) = usage(ctx, Some(a.id), 10)
  let #(u2, ctx) = usage(ctx, None, 20)
  let #(u3, _ctx) = usage(ctx, None, 30)
  let adjustment = UsageRow(..u3, adjustment: True)

  // Initialize stats model and execute successive usage transactions.
  let model = storage.empty_stats()
  let #(model, first) =
    commit_ok(
      store,
      model,
      Tx(writes: [InsertEntry(a), InsertUsage(u1)], expected: []),
    )
  let #(_, _) =
    commit_ok(
      store,
      model,
      Tx(writes: [InsertUsage(u2), InsertUsage(adjustment)], expected: []),
    )

  let assert Ok(rows) = storage.scan_usage(store, storage.usage_scan())
    as "conformance storage check"
  let assert [r1, r2, r3] = rows as "conformance storage check"
  assert r1.id == u1.id && r1.entry_id == Some(a.id) && !r1.adjustment
  assert r2.id == u2.id && r2.entry_id == None
  assert r3.id == u3.id && r3.adjustment

  // Verify sequence monotonicity and payload accuracy across usage rows.
  assert r1.seq < r2.seq && r2.seq < r3.seq
  assert r1.usage == u1.usage
  assert r1.details == u1.details

  // Descending and limited.
  let assert Ok(newest) =
    storage.scan_usage(
      store,
      storage.usage_scan()
        |> storage.usage_order(storage.NewestFirst)
        |> storage.usage_limit(1),
    )
    as "conformance storage check"
  let assert [only] = newest as "conformance storage check"
  assert only.id == u3.id

  // Catch-up read: everything after a persisted high-water seq.
  let assert Ok(catch_up) =
    storage.scan_usage(
      store,
      storage.usage_scan() |> storage.usage_seq_range(Some(r1.seq + 1), None),
    )
    as "conformance storage check"
  assert list.map(catch_up, fn(row) { row.id }) == [u2.id, u3.id]

  // A zero or negative limit returns no rows — never "no limit".
  let assert Ok(zero) =
    storage.scan_usage(store, storage.usage_scan() |> storage.usage_limit(0))
    as "conformance storage check"
  assert zero == []
  let assert Ok(negative) =
    storage.scan_usage(store, storage.usage_scan() |> storage.usage_limit(-1))
    as "conformance storage check"
  assert negative == []
  let _ = first
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"
  Nil
}

// Proves close semantics (pi §1.5): idempotent — a second close still
// answers `Ok(Nil)` — and a closed handle refuses reads in-band with
// `HandleClosed` while a commit against it faults rather than crashing.
/// Verifies operations on closed storage handles return HandleClosed.
fn close_checks(backend: Backend(handle)) -> Nil {
  let store = backend.open("close")
  let ctx = new_ctx()
  let #(a, _ctx) = message(ctx, None, "a")
  let #(_, _) =
    commit_ok(
      store,
      storage.empty_stats(),
      Tx(writes: [InsertEntry(a)], expected: []),
    )
  let assert Ok(Nil) = storage.close(store) as "conformance storage check"

  // Idempotent.
  assert storage.close(store) == Ok(Nil)

  // Reads on a closed handle are refused in-band.
  let assert Error(HandleClosed) =
    storage.get_register(store, register.StrandLeaf, "main")
    as "conformance storage check"
  let assert Error(HandleClosed) = storage.stats(store)
    as "conformance storage check"

  // Commits on a closed handle fault in-band.
  let assert Error(Faulted(_)) =
    storage.commit(store, Tx(writes: [], expected: []))
    as "conformance storage check"
  Nil
}
