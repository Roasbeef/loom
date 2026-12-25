# The durability plane

A Loom session is a conversation that survives having its process killed at
any instant. The durability plane provides that guarantee. It consists of
three stores (the conversation tree, mutable registers, and a cost ledger),
one atomic commit primitive, and two interchangeable backends (in-memory and
SQLite) behind a single interface. The plane stores rows and answers
queries, and knows nothing about models, tools, or sandboxes. Everything
above it, starting with the orchestration plane's strands and operations,
is built out of those two operations.

The code lives in the `core` and `storage` packages. A conformance suite
defines whether a backend is correct.

## The three stores

Every durable payload in a session lives in exactly one of three stores.

```
  entries    the conversation tree     write-once, never modified
  registers  current mutable state     namespaced cells, replaced in place
  usage      the cost ledger           append-only rows
```

**Entries** are the conversation itself. An entry is a complete stored row:
its placement (`id`, `parent`, `seq`, `ts`) and its payload together. A
read therefore returns exactly what was committed, with no materialization
step and no join. There are four kinds (message, compaction, branch
summary, and custom), and the plain message is by far the most common:

```gleam
MessageEntry(id:, parent:, seq:, ts:, message: AgentMessage, terminate: Bool)
```

A `CompactionEntry` is a self-contained checkpoint. It carries the complete
retained suffix of the conversation rather than a pointer back into
history, because context assembly never reads past a compaction. A
`BranchSummaryEntry` records what an abandoned branch contained. A
`CustomEntry` carries an application payload under a named type. That name
is structural: branch queries filter on it without touching the payload.

**Registers** are the only mutable store. A register is a cell addressed by
a namespace and a key; a write replaces the previous value and keeps no
history. The namespace set is closed, and each namespace fixes the shape of
its keys and the type of its values:

- `strand.leaf` is keyed by strand name and holds an entry id.
- `op.state` is keyed by operation id and holds that operation's complete
  current state.
- `pending.entry` is keyed by a reserved entry id.
- `fact.*` is the shared blackboard.

Ownership is built into the key structure, so almost no cell has two
writers. The rich value types behind these namespaces belong to the
orchestration plane. Storage therefore stores a register value as a tagged
JSON payload that its owning package decodes, and never needs to
understand an operation state to write one.

**Usage** is an append-only ledger of cost rows, each optionally naming the
entry it belongs to. It is the billing source of truth.

Everything else that looks like state is a *projection*: derived,
rebuildable, and without authority. The session statistics and the SQLite
branch index are both projections. Where a projection disagrees with the
store it derives from, the store is right, which is why the conformance
suite checks statistics against the ledger sum after every commit.

## The tree, branches, and strands

Entries form a tree, not a list. Each entry names its parent or is a root,
and a parent that does not exist is corruption rather than a dangling
reference. Two entries may share a parent; that is what branching is, and
nothing is rewritten to make room for it.

A **branch** is not a stored object. It is the path from an entry back to
the root, computed on demand. The `BranchScan` query processes that path in
a fixed pipeline:

1. Order it (newest-first by default).
2. Stop *inclusively* at the first entry matching a stop condition.
3. Filter by kind or custom type.
4. Apply an exclusive seq cursor for paging.
5. Apply a row limit.

The stop truncates the path before the filter and the cursor see it, so a
scan never runs past its stop to fill a page. The compaction that ends a
context window ends the scan even when a filter would have dropped that
compaction from the results.

A **strand** is a named line of work: the main conversation, a subagent, or
a parallel attempt. Strands are processes in the orchestration plane, but
their durable footprint lives entirely in registers: a cursor into the tree
in `strand.leaf`, plus configuration and machine state. Spawning a subagent
at an arbitrary point in history therefore means creating a new strand name
whose leaf register points there. The tree is shared; the cursors are not.

## Identity

Every durable id (entry, usage row, operation) is a UUIDv7: 48 bits of
Unix-millisecond mint time, then version and variant bits, then 74 bits of
randomness. That layout has three consequences:

- The mint time reads back out of an id without consulting storage.
- The canonical lowercase text form sorts lexicographically in mint order,
  so an id is a stable tiebreaker wherever rows are ordered by text.
- An id can be minted *before* the row it names exists, which lets a
  transaction reserve an id for output not yet produced.

Minting is pure. A `Generator` threads two injected inputs, a `Clock` and a
seeded SplitMix64 state, through every mint and returns a successor
generator that the caller must thread onward. Two generators built from the
same clock and seed produce identical id sequences, so a test that needs
reproducible ids passes a constant while the runtime seeds from real
entropy. Nothing in `core` reads a system clock or a random source itself.

Tool results are the one special case. They are minted with
`mint_follower`, which copies the leader's 48-bit time prefix and draws a
fresh random tail:

```gleam
pub fn mint_follower(generator: Generator, of leader: EntryId) -> #(EntryId, Generator)
```

An assistant message and the results of its tool calls therefore stay
contiguous under id order, even when a slow tool pushes a result into the
next second, or the next day.

Ids are minted; `seq` is not. A **seq** is a sequence number that storage
assigns at commit, strictly increasing within a session. Ids record when
something was created. Seqs record the order in which it became durable,
and only storage assigns them.

## Transactions

A transaction is the unit of durability: an ordered list of writes plus a
list of expectations. There are four kinds of write:

```gleam
pub type Write {
  InsertEntry(entry: Entry)
  InsertUsage(row: UsageRow)
  SetRegister(ns: RegisterNs, key: String, value: RegisterValue)
  DeleteRegister(ns: RegisterNs, key: String)
}
```

Five rules govern every commit, and both backends enforce all five.

**All or none.** No reader ever observes a state in which some of a
transaction's writes exist and others do not. If a transaction's third
write names a duplicate id, the first two are undone.

**Writes apply in order; seqs increase strictly.** Each write consumes the
next seq, in write order, so an entry may name a parent inserted earlier in
the same transaction. Gaps are legal and normal: a transaction that sets a
register between two entry inserts leaves those entries with non-adjacent
seqs. Rely on monotonicity, never on adjacency.

**Write-once means write-once.** Entries and usage rows share one
session-wide id namespace, and writing either kind under an existing id is
corruption, not an update. The `seq` and `ts` fields inside an
`InsertEntry` are placeholders that storage overwrites at commit.

**Registers replace.** A set overwrites and a delete removes. Deleting an
absent cell is a no-op, and a deleted cell is indistinguishable from one
that never existed.

**Expectations are checked first.** This rule is the subtle one; the next
section covers it. Whatever the reason for a refusal, a failed commit
consumes nothing, not even seqs. A session that rejected a hundred
transactions is byte-for-byte the session that never saw them.

## Expectations: optimistic concurrency, made concrete

Every register cell records the seq of the write that last set it, and a
transaction may name the seqs it computed against:

```gleam
pub type SeqExpectation { Expect(ns: RegisterNs, key: String, seq: Option(Seq)) }
```

`Some(n)` means *this cell must still be at seq n*; `None` means *this cell
must not exist*. Storage evaluates every expectation against the
pre-transaction state before applying any write. On failure it returns
`StaleExpectation` naming the first expectation that did not hold, and
applies nothing. This is compare-and-swap (read a value, do some work,
commit only if nobody changed it meanwhile) over a set of cells, in the
same atomic step as the writes.

The main pattern it protects is placing queued input. Queued input is
staged into a `pending.entry` register keyed by an entry id reserved in
advance. It is later *placed*: turned into a real entry, removed from the
queue, and made the strand's new leaf, all in one transaction.

```gleam
Tx(
  writes: [
    InsertEntry(queued),
    DeleteRegister(register.PendingEntry, queued_key),
    SetRegister(register.StrandLeaf, "main", register.leaf_value(Some(queued.id))),
  ],
  expected: [
    Expect(register.PendingEntry, queued_key, Some(staged.first_seq)),
  ],
)
```

The expectation says: place this only if it is still the item I staged,
unchanged since seq `staged.first_seq`. Suppose a strand staged the item,
crashed, and restarted, and the queue moved on while the old attempt was
still in flight. Without the expectation, the stale attempt would insert an
entry whose content no longer matches the queue and delete a pending value
it never wrote. The result would be two rows that disagree, discovered much
later if ever. With the expectation, storage refuses the stale commit; the
strand reloads the current state and replans.

The orchestration plane relies on the invariant this preserves: at every
commit boundary a queued id has a register *or* an entry *or* neither,
never both. The insert, the delete, and the leaf move are one transaction
guarded by one expectation. So there is no instant at which both exist,
and none at which the leaf points at an entry that was never placed. A
transaction with no writes and only expectations is also legal, so a bare
assertion about the store is a commit like any other.

## One writer

Loom avoids concurrent writers rather than coordinating them, and enforces
that at two levels.

Inside the node, both backends are actors. Every commit and every read is a
message to one process, and ordering is mailbox order, so transactions on
one session are serialized by construction. The intended owner is the
runtime's single storage-writer process. Even under accidental sharing, two
callers cannot interleave inside a transaction, and expectations catch the
interleaving they *can* have.

Across OS processes the actor guarantees nothing, and write-ahead logging
(WAL) lets two processes alternate writes to one file. The SQLite backend
therefore adds a **fenced lease**: a row naming the current owner, a
monotonic fence number, and an expiry. The lease works as follows:

1. Opening a session file acquires the lease. While a live lease is held,
   `open` refuses with `LeaseHeld`, naming the holder.
2. Once the lease expires, a newcomer steals it and *bumps the fence*.
3. Every commit re-reads the lease inside its own transaction and proceeds
   only if the stored `(owner, fence)` pair still matches its own. A
   fenced-out writer that wakes up and commits gets `Faulted` and applies
   nothing.
4. `close` deletes only the writer's own pair, so a stale owner shutting
   down cannot release its replacement's lease.
5. An idle writer keeps ownership by renewing on a timer.

The fence bump in step 2 is what makes the old holder harmless. The
conformance suite runs two writers through exactly this sequence, down to
checking that the refused commit left no row behind.

## The two backends

Both backends implement one interface, a record of functions over an
opaque handle, so callers are written once: `commit`, `get_entries`,
`get_register`, `get_registers`, `list_registers`, `scan_branch`, `scan_entries`,
`scan_entry_heads`, `scan_usage`, `stats`, `close`. Commits fail with `CommitError`
(`StaleExpectation`, `Corruption`, `Faulted`); reads fail with
`StorageError` (`CorruptRow`, `UnknownEntry`, `BackendFault`,
`RegisterReadLimitExceeded`, `HandleClosed`). Closing is idempotent, and a valid
read on a closed handle returns an error value rather than crashing the caller.

[Protocol 114](../../protocol-change/114-bounded-register-reads.md) adds one exact-key
bulk read: at most 128 raw keys in one namespace, with existing cells and their
sequences returned as a dictionary. Oversized requests fail before backend
admission, including after close. Missing keys are omitted, duplicates collapse,
and only selected payloads are decoded. Each accepted call has one snapshot;
separate calls do not share one. SQLite uses the existing namespace/key index
and one parameterized statement, not a namespace scan followed by filtering.

### Memory

The memory backend is the storage model written as pure data structures: a
`MemoryState` of entries, a children index, registers, the ledger, the
statistics projection, and the next seq. Every mutation is a pure function
that returns either a fully applied successor state or an error and no
state at all, so all-or-none holds by construction. A thin actor wraps that
state to provide the handle and thread the injected clock. Branch scans
walk parent pointers and pass the path to the same refinement pipeline that
SQLite feeds from its index.

### SQLite

The SQLite backend keeps one database file per session. The file *is* the
session: corruption is confined to it, deleting a session means unlinking
a file, and moving a session between machines means copying one.

```sql
entries(id PK, parent_id, seq, type, custom_type, ts, payload) WITHOUT ROWID
registers(ns, key, seq, value, PRIMARY KEY(ns, key))
usage_ledger(id PK, seq, entry_id, adjustment, usage, details) WITHOUT ROWID
branch_entries(branch_id, entry_id, entry_seq, entry_type,
               PRIMARY KEY(branch_id, entry_id)) WITHOUT ROWID
branch_meta(branch_id PK, tip_entry_id, tip_seq, base_branch_id, base_seq)
session(created_at, storage_version, message_count, usage_payload, next_seq, ...)
writer_lease(owner_id, fence, expires_at_ms)
```

Payloads are JSON blobs. The columns beside them are exactly the fields
that queries filter and order on, so no query plan decodes a payload to
decide whether it needs the row. Indexes cover those columns: parent and
seq on entries, seq on the ledger, three on the branch index, and a unique
index giving a tip entry at most one segment. The single `session` row
carries both the seq allocator and the statistics projection.

Register reads still select current rows, but the SQLite actor reuses successful
decodes of identical complete payload bytes through
`storage/internal/register_cache`. Returned sequences always come from the
current query. This also preserves detection of external same-sequence edits
and corrupt rows. The inventory holds at most 64 blobs and 256 KiB of encoded
bytes, bypasses larger blobs, and clears on overflow or close, including failed
close. Encoded inventory limits do not describe decoded heap size. A working
set that repeatedly exceeds the limits can pay admission overhead without reuse.

Session databases use WAL so ordinary snapshot readers can coexist with the
writer. Every session write transaction opens with `BEGIN IMMEDIATE`,
because allocating a seq range reads `session.next_seq` before writing it.
A deferred transaction could take a read snapshot it cannot upgrade, and
waiting longer for a lock would not repair that stale snapshot.

The internal snapshot reader can capture bounded register pages through
`storage/snapshot.KeyPage`: a literal namespace/prefix, an exclusive key
cursor, and at most 100 headers. SQLite applies the key range and limit
before accounting the page's bytes and copying values, within the capture's
short deferred transaction. Each later page takes a fresh cut; no transaction
stays open between calls. Complete selections keep their original metadata
budget, and a selected page still refuses an oversized cell explicitly.

### Shared SQLite tuning and transaction intent

`storage/sqlite_policy` is the common tuning point for the session,
catalogue, and search databases. Its defaults select WAL and a five-second
busy timeout. Typed record overrides select a database-specific journal
mode, foreign-key policy, busy timeout, or optional cache target in KiB.
The catalogue enables foreign keys for its principal and membership tables;
the existing conversation and search schemas keep their prior policy.

Connection-local settings apply before admission. Journal configuration
runs as a separate step because changing the journal can write the file
header, and a session opener validates the stored version and claims its
lease before that step. Schema identity and version PRAGMAs, and the
rewrite's WAL checkpoint, stay with their database lifecycle code; they are
not tuning defaults. PRAGMA execution uses the binding's busy-total command
path, so contention returns an error instead of crashing a query decoder.

The sqlc/parrot layer distinguishes result shapes, not transaction intent.
`:one` and `:many` produce row decoders; `:exec` produces a command. A
write can return rows, so those annotations cannot select read versus
write transactions. The owning data access layer (DAL) makes that choice.
Catalogue pages and compound default reads use deferred snapshots.
Creation, membership changes, and other read-then-write operations use
immediate transactions. A contention test holds an independent write
reservation and verifies that metadata reads still succeed while a
mutation reports `Busy`.

### A project's details and members (versions 26 and 27)

Catalogue version 26 (`protocol-change/138`) adds two tables beside the project
rows of version 20. `catalogue_project_details` holds a project's name,
description, instructions and a `revision` that counts their changes, and has no
row until something was said. `catalogue_project_sessions` holds one row for
each session the owner put in a project, keyed by the session. Version 27
(`protocol-change/139`) adds the `routing_note` column to the first. Both are the only
record of what they hold. They are here and not in the project's ledger because
a session's builder reads them while the project's actor waits for that build.

A write of the details compares the revision the writer read with the stored one
in the same immediate transaction, so a stale write is refused and replaces
nothing. Moving a session between projects removes one row and inserts the other
in one transaction. Deleting a session removes its membership with it, while the
rows of a router or a worker still refuse the deletion.

### The insights copy in the catalogue (version 25)

Catalogue version 25 (`protocol-change/135`) adds three tables beside the
registrations: `catalogue_insight_copies` (one row for each session: the
derived projection a reader's app draws, its point `(generation, lineage)`,
its `revision` and its status), `catalogue_insight_caught_up` (one row for each
reader and session: how far that reader has seen) and `catalogue_insight_marks`
(a reader's mark on one card). All three name `catalogue_sessions`, and the
last two name `access_principals`. The copy is derived data written after the
session's store commits, so it can lag but is never the only record.

`storage/insights` is their typed surface. It treats `view` and `cards` as
opaque encoded text and never parses them, so encoding stays in the machine
and decoding in the reader, outside the registry's turn. Its rules:

- A copy write is one guarded upsert in an immediate transaction with a read
  of the session's custody. SQLite evaluates the guard `(generation, lineage)
  >=` the stored pair in the statement that writes, so a late write at an older
  point cannot replace a newer copy or bring back a deleted one. A write for
  a session that has moved away is refused (`MovedAway`). A copy over 10 MiB, or
  with `cards` over 96 KiB, is stored by the same call as the `too_large`
  state with no view and no cards, never in part. Two writes at one point are
  not ordered by the guard; the machine's single sender and the registry's one
  mailbox order them.
- A press reads the copy and the reader's mark and writes the mark in one
  immediate transaction. It caps the sequence and the brief number at the
  stored copy's, keeps the larger of the old and new values at one point, and
  is refused at another point or for another row of the copy (the press carries
  the view's nonce, compared with the generation and lineage; the revision is
  not compared; a line mark is judged the same way), so two devices pressing together, or a press
  racing a copy write, apply one after the other and cannot raise a mark above
  the copy it was capped at.
- A reader holds at most 2,000 line marks on a session. A new card past that
  replaces the reader's oldest mark in the same transaction.
- Deleting a session, finishing a move and importing a session remove all three
  tables' rows for it in the transaction that changes the custody, so a reused
  session id inherits nothing and a failed move removes nothing. "Delete
  insights" calls `insights.erase`, which writes the `off` stub of the new
  generation and removes every reader's marks together.
- A value the table would refuse (a model name outside 1 to 128 bytes, a
  generation outside 0 to 2,147,483,647, a negative sequence, a card id outside
  1 to 64 bytes, an integer that does not fit 64 bits) is named and refused
  before any SQL. The copy write is fire-and-forget, so the machine cannot be
  the one to replace a bad copy: for a bad value other than the generation or
  lineage, the same call writes a valid copy of status `failed` at the same
  point, through the same guard and custody check, in one transaction, so the
  old row cannot go on looking current. A bad generation or lineage has no point
  to write at and is only logged.
- Each copy row has a nonce made when it is inserted. The view token is
  `generation.lineage.revision.nonce`, so a row that is removed (a deleted
  session, or one moved away and back) and written again cannot be mistaken for
  the copy a reader held a page of, though its numbers repeat.
- A caught-up mark stores the time of the record at its sequence: the copy's own
  time when the sequence is the one the copy covers, the old mark's time when
  its sequence is kept, and otherwise the time the reply gave, but no later than
  the copy's time for its newest covered record. It is never a clock reading.
- Reads take a `session_id` and a `reader_id` and read exactly that reader's
  rows. The module checks no access: the caller decides who may see a session,
  as everywhere in the catalogue, and does it before it reads.

### The segmented branch index

Walking parent pointers is fine in memory but costs one SQL query per
ancestor. The SQLite backend therefore maintains a private index of
**segments**. A segment is a run of the tree: rows in `branch_entries`
tagged with a segment id, plus a `branch_meta` row naming its tip and,
optionally, a **base**. A base is another segment plus a seq; the base
segment's contents up to that seq count as this segment's. A segment
logically contains its own rows above the base seq plus everything the base
covers below it.

Appending at a tip is one insert and a tip update. Diverging takes three
steps. The new segment copies rows from the parent back down to the newest
compaction on that path. It links its base to the segment it diverged from,
at that compaction's seq. Everything older stays reachable through the
link. Bounding the copy at a compaction keeps the index from growing
quadratically with branching. The bound is safe because a context scan
stops at the first compaction anyway.

```
  entries:   e1 ─── e2 ─── c3 ─── e4 ─── e5        (c3 is a compaction)
                                    └──── f6

  segment b1   rows: e1 e2 c3 e4 e5     tip e5   base: none
  segment b6   rows: e4 f6              tip f6   base: b1 through c3
```

A scan from `f6` reads b6's rows down to c3's seq, then continues in b1
from c3 toward the root. Two rules make that correct, and both are easy to
get wrong:

1. **A base must cover the anchor within its own logical range.** Finding
   the anchor in a base's *ancestor* is not enough, because the chain would
   then claim a range it does not hold. The code satisfies this rule by
   construction: it resolves the covering segment through a *physical*
   `branch_entries` row for the parent, which always lies inside that
   segment's own range.
2. **The search for the newest compaction must traverse the base chain.**
   Checking only the newest physical segment can miss a compaction that
   lives in a base, and the new segment would then copy too much or link at
   the wrong boundary. The search walks segment by segment with a shrinking
   seq cap until it finds a compaction or reaches the root.

A cyclic base chain is reported as corruption rather than looped over.
Scans page through segment windows, decode only rows the pipeline can still
emit, and stop once the limit is met. Reading the newest fifty entries
therefore touches roughly fifty rows, however long the session is.

### Query plans as an enforced contract

The query plan is part of the backend's contract, because an index the
planner declines to use leaves a table scan with extra bookkeeping. The
segment page query reads `FROM branch_entries b CROSS JOIN entries e ON
e.id = b.entry_id`. The `CROSS JOIN` is required: it forces
`branch_entries` to be the outer loop, which makes the plan a covering
index search plus a primary-key probe into `entries`. The backend exposes
the `EXPLAIN QUERY PLAN` output, and the conformance suite asserts on it.
The first step must be a covering search on `ix_be_seq` with `entries`
probed by key; any `TEMP B-TREE FOR ORDER BY` or scan of `entries` fails
the build. CI therefore catches a schema change that loses an index, before
it shows up as a slow session months later.

## Parse fully, or report

Every durability boundary decodes with a **total decoder**: a function that
returns either a fully constructed value or a structured
`CorruptionReport`, never crashing and never half-succeeding. A report
states where the bad data was found, which key or offset it concerned, what
a well-formed value would have looked like, and an excerpt of what was
there instead. Reports are plain data, so they can be logged, stored, and
passed across process boundaries.

The rule holds at the four boundaries the plane owns:

- the JSON parser and codecs for entries, registers, and ledger rows;
- the msgpack codec for the effect-plane framing protocol;
- id text parsing, which rejects anything that is not a well-formed UUIDv7
  with the right variant bits;
- the closed namespace and entry-kind vocabularies, where an unknown name
  is corruption rather than a value to ignore.

It holds for *our* boundaries only. Third-party wire formats are read
leniently, because strict decoding of a foreign vocabulary breaks against
real proxies and gains nothing. The line is ownership: data we wrote must
decode exactly as written, or it is damaged and we report it.

## After a crash

A transaction is atomic in both backends, so a crash lands before or after
a commit, never inside one. There is no torn write to detect, no journal to
replay by hand, and no inference from absence. Nothing in this plane runs
an effect either. It stores the record that an effect is about to happen
and, later, the record of how it settled, so a crash between the two leaves
the first record for recovery to find.

Recovery reconstructs nothing. It reads a handful of registers by key (the
strand's state, leaf, and configuration, and the current operation's
metadata and state), validates the entries and registers they name, and
resumes. Register reads are the cheapest thing the store does, which is why
the durable program counter is a register and not a log.

A file-backed session adds two steps at restart. WAL recovery restores the
file to its last committed state, and the lease determines who writes next:
the crashed process's lease expires, the new process steals it with a
bumped fence, and any zombie writer from before the crash is refused at its
first commit.

## The conformance suite is the definition of correct

"Correct" for a backend means passing `conformance/storage_suite`: one
suite, parameterized over a backend constructor and run against both
backends. Adding a third backend means writing an `open` function and
running the suite.

The suite proves:

- all-or-none atomicity, including that a failed transaction leaves no
  trace and consumes no seqs;
- strictly increasing seqs with legal gaps, and write order within a
  transaction;
- the shared id namespace, where any duplicate is corruption;
- register set, replace, delete, delete-absent, recreate, and prefix
  listing;
- the full expectation matrix, from expect-absent on a present cell to
  several expectations guarding one commit;
- the placement pattern end to end;
- branch scans across ordering, stops by kind and by id, filters, cursor
  paging, limits, and the interaction of stop with cursor;
- entry and ledger scans, with catch-up reads from a persisted high-water
  seq;
- statistics equal to the ledger sum after every commit;
- close semantics.

The hardest clause is a branching torture script. After every commit,
*every* entry ever written must scan to exactly its root path, which the
suite tracks independently by parent pointers. This proves that stale
branches stay valid and that chained segments yield the exact ancestor
chain with no gaps and no duplicates. Three further checks are SQLite-only,
because they concern the file rather than the model: the writer-lease duel,
the query-plan assertions, and the branch-index metadata invariants (one
segment per divergence, unique tips, and every base naming a live segment
strictly below its own tip).

A perf smoke test builds a 10,000-entry single-strand session, scans the
newest 50 entries twenty times, and reports the median. In the development
container the result is **p50 ≈ 2.1 ms, worst case ≈ 2.5 ms**, against the
milestone target of p50 under 5 ms. The test prints rather than fails,
since a shared container gives no stable millisecond guarantees worth
hard-failing on. It still shows that the segmented index works: the number
barely moves as the session grows, because a scan reads a window rather
than a history.

## Operations over whole sessions

Everything above works inside one session. `session/repo` holds the three
administrative operations that work on a session as a whole: **fork**,
which copies a session into a new one; the **precise rewrite**, which
changes stored payloads in place; and **erasure**, the text transform the
rewrite exists to run. They are repository tooling above the harness. The
conversation protocol does not reach them: its `fork` command makes a new
strand in the *same* session, as described under
[the tree, branches, and strands](#the-tree-branches-and-strands).

Fork and rewrite are defined over a **quiescent** source, one that no
writer is committing to. The storage actor serializes each read, but a
copy made from several reads could still observe two half-states if the
writer committed between them. The SQLite rewrite enforces quiescence by
holding the writer lease for its whole run. The other operations trust
their caller.

### Fork

`repo.fork` copies one coherent view of a source session into a fresh
destination session and never modifies the source. `ForkBranch(strand,
at)` copies the path from entry `at` back to the root. The destination
gets one `main` strand whose leaf is `at`, seeded from the named source
strand's configuration if it has one. `ForkTree` copies every entry and
every strand's configuration and leaf.

Entries keep their ids; the destination assigns its own seqs and
timestamps at commit. Names (`fact.name`) are copied, and entry labels
(`fact.label`) are copied only when their entry is. Every destination
strand starts with a fresh, idle `StrandState`. Operation, pending, and
last-result registers are never copied, and neither are usage rows, so
the destination's cost ledger starts at zero. `fact.custom` cells are
application data and are not copied either. The one exception is identity:
the destination gets a newly minted `session/id`, and the source's id is
written beside it as `session/parent`.

The destination must be fresh. A destination that holds entries is
refused with `ForkDestinationNotEmpty`, and one that an earlier open
already identified is refused by an expectation that `session/id` is
absent. All of the copy is **one destination transaction**. A crash or
refusal before it commits leaves a destination with no entries and no
identity, which a retry can reuse; a failure after the destination opened
closes it. The SQLite catalog row's copy of the identity is written after
the commit, and every open repairs it if that write was lost.

### Precise rewrite

`repo.rewrite_sqlite` (implemented as `sqlite.rewrite_into`) is the only
sanctioned exception to "entries are never modified". It runs on a
**closed** session file: an unexpired writer lease refuses it with
`RewriteLeaseHeld`. It applies two transforms supplied by the caller. The
entry transform may replace an entry's payload but must keep its id,
parent, and kind. The value transform may replace any register payload
or usage-ledger `details` blob. Either transform can abort the whole
rewrite by returning a `CorruptionReport`.

The SQLite rewrite runs in this order:

1. Check that the path is a current-version session file, then claim the
   writer lease under the reserved owner `rewrite`, with a 10-minute TTL.
   An expired lease is stolen with a bumped fence, as any opener would.
2. Delete any `<path>.rewrite` copy left by a crashed earlier rewrite.
3. Checkpoint the WAL with `TRUNCATE`, so the `-wal` file is empty. If a
   lingering reader prevents a complete checkpoint, the rewrite refuses.
4. Copy the file with `VACUUM INTO <path>.rewrite`.
5. In one transaction on the copy: run both transforms over every entry,
   register, and usage row, clear the lease table, and increment the
   `generation` counter in the session metadata. Then `VACUUM` the copy,
   so replaced bytes do not survive in free pages.
6. Re-read the lease in the original. If a writer stole it because the
   rewrite outlived its TTL, abort, so that writer's commits are kept.
7. Rename the copy over the original, close the old connection, and
   delete the old `-wal` and `-shm` siblings.

Because ids, parents, kinds, and seqs are unchanged, the tree and the
segmented branch index stay valid and are not rebuilt. In `entries`, only
the `payload` and `custom_type` columns change; registers change only
`value`, and usage rows change only `details`. Usage amounts are unchanged, so the
statistics projection stays correct as well.

Readers outside the file are a different matter. Anything that folded or
indexed the old payloads still holds them, and the seq frontier cannot
detect the change because no seq moved. The `generation` counter is how
those readers find out. `sqlite.generation(path:)` reads it without taking
the lease, and the projection driver, the search index, and the memory
extraction cursors each compare it against the generation they last
folded under. A mismatch discards the derived state and rebuilds it from
seq zero. [Events](events.md#the-driver-and-what-a-rewrite-does-to-it)
describes the driver's check, and
[rewrite invalidation](events.md#rewrite-invalidation) the search index's.

`repo.rewrite_memory` is the in-memory version. It builds a new memory
session from the transformed entries, every register (transformed, never
dropped), and every usage row, and returns it as a new handle; the source
stays open and unchanged. The memory backend stores no generation, and a
new handle is the invalidation.

### Erasure

`repo.erase_text` and `repo.erase_value` build the two transforms from
one needle and one replacement. Each replaces the needle in every JSON
string value and leaves object keys alone. `erase_text` works on an
entry's canonical JSON encoding, so it reaches message text, thinking,
tool-call arguments, tool-result details, summaries, custom payloads, and
the retained-tail copies inside compaction entries. It then decodes the
result through the entry codec, so a needle that matches structural
vocabulary (a stop reason, an id) aborts the rewrite as corruption rather
than leaving an unreadable store. Register and usage payloads have no
codec at this boundary; a needle that overlaps an id they carry surfaces
as corruption when the machine codecs next read the cell. Keeping the
needle out of the replacement is the caller's obligation, and nothing
checks it.

The contract is that after an erasure the needle appears nowhere in the
new file's raw bytes: entries, registers (queued input, tool arguments,
compaction preparation, facts), and usage details. The WAL truncation and
the two vacuums exist to make that hold for free pages and WAL frames
too. What remains in the file is everything except the matched text:
every entry row with its id, parent, seq, timestamp and kind, every
register cell, and every usage row with its amounts.

The rewrite reaches only the one session file. It does not touch the
session's blob directory, where large tool outputs overflow in full, or
any session previously forked from this one, or any copy of the file.
Derived stores such as the search index keep the old text until they next
sync under the bumped generation.

### If an operation is interrupted

| Operation | Interrupted before completion | State afterwards |
|---|---|---|
| Fork | Crash or refusal before the copy commits | Source unchanged. Destination has no entries and no identity, and can be reused. A SQLite destination's lease expires on its TTL. |
| Fork | Crash after the copy commits | Fork complete. A missing catalog-row identity is repaired on the next open. |
| SQLite rewrite | Crash before the rename | Original content unchanged. A `<path>.rewrite` copy may remain and the `rewrite` lease blocks opens until its 10-minute TTL passes; the next rewrite deletes the copy. |
| SQLite rewrite | Failure before the rename | Copy deleted, `rewrite` lease released, original unchanged. |
| SQLite rewrite | Crash after the rename | Rewrite complete and unleased. Leftover `-wal`/`-shm` siblings cannot replay old pages, because the WAL was truncated before the copy. |
| Memory rewrite | Any failure | Source unchanged and still open; the partial destination is closed. |

## Where the code lives

| Path | What it holds |
|---|---|
| `core/ids.gleam` | Opaque `EntryId`/`UsageId`/`OpId`, the injected UUIDv7 `Generator`, follower minting, `Seq`. |
| `core/clock.gleam` | The injected time capability: real, fixed, and stepping clocks. |
| `core/entry.gleam` | The four `Entry` variants and `UsageRow`, with their invariants. |
| `core/register.gleam` | The closed `RegisterNs` set, `RegisterValue`, and the leaf codec. |
| `core/message.gleam` | The `AgentMessage` family and the `Usage` cost shape. |
| `core/tx.gleam` | `Write`, `Tx`, `SeqExpectation`, `CommitResult`, `CommitError`. |
| `core/json.gleam` | A pattern-matchable JSON value with a total parser and serializer. |
| `core/codec.gleam` | Total JSON codecs for every durable type. |
| `core/msgpack.gleam` | The canonical msgpack subset the framing protocol uses. |
| `core/corruption.gleam` | `CorruptionReport` and its constructor. |
| `storage/storage.gleam` | The backend-agnostic handle, the scan query types, the commit rules. |
| `storage/memory.gleam` | The pure `MemoryState` model plus its actor wrapper. |
| `storage/sqlite.gleam` | Schema, lease, commit path, segmented index, plan introspection. |
| `storage/sqlite_policy.gleam` | Shared tuning defaults and typed per-database overrides, split around ownership admission. |
| `storage/catalogue.gleam` | Daemon registrations, defaults and membership-filtered metadata pages. |
| `storage/access.gleam` | Stable principals, credential digests and session membership. |
| `storage/insights.gleam` | The catalogue's insights copy, caught-up marks and line marks (version 25). |
| `storage/internal/branch.gleam` | The shared stop/filter/cursor/limit pipeline. |
| `storage/internal/register_query.gleam` | The bounded exact-key SQL statement and bindings shared by the actor and query-plan test. |
| `session/repo.gleam` | Session-level administration: fork, the precise rewrite for both backends, and the erasure transforms. |
| `conformance/storage_suite.gleam` | The suite that defines correctness. |

Each path is relative to its package's source root: `core/ids.gleam` is
`packages/core/src/core/ids.gleam`. For intent and contracts,
`docs/loom-design.md` §3 covers this plane's place among the three planes,
`docs/loom-implementation-spec.md` Part 1.1–1.2 holds the frozen
interfaces, and `docs/spec-gaps.md` records where implementation refined
the spec.
