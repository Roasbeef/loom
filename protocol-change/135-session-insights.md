# protocol-change/135: session insights, stored cells, the catalogue copy, reads and commands

**Status**: ACCEPTED 2026-12-01 (decisions 1 to 8 of "Decisions accepted" below, in the owner's words "Accept all"), for slices 2 and 3 of
[`docs/design-notes/session-insights.md`](../docs/design-notes/session-insights.md).
The owner accepted autonomous protocol changes for this work. 135 and catalogue
version 25 are the next free numbers today (the tree ends at 134 and version 24;
no open pull request names either). [`setup-wizard.md`](../docs/design-notes/setup-wizard.md)
also proposes 135. **The change that lands second takes the next number, and
the number is confirmed when this one lands.**
**Affects**: the session store (reserved prefix `insight/`, six kinds of cell);
the catalogue (version 25, three tables, three deletes in the session-delete
path, one delete in `finish_move`); `storage/catalogue` and `client/daemon/manager`; the control socket (four reads, five
commands, all additive); a new machine `client/session_insight`;
`client/gateway` (one refusal); `session_view/insight` and the cards branch (changes
to main as merged in #1429, section 12); `loom.toml` (`[insights]`, one key). No frozen type of spec Part 1 changes.
**Builds on**: [001](001-branch-summary-from-id.md), [006](006-exec-exit-cancelled.md)
(format), [050](050-session-activity.md) (epoch, identities, members, 60,000
bytes), [072](072-strand-history-read.md), [113](113-session-agency-limits.md)
(a per-session table and its delete order), [119](119-attention-records.md),
[120](120-attention-feed.md), [122](122-attention-catalogue-summary.md) (a copy
written after the store commits), [134](134-session-timeline.md).

Marks: **[S2]** built in slice 2 (the daemon), **[S3]** slice 3 (reads, marks,
apps), **[S1]** a change to slice 1, which merged as #1429; the D list is a list of changes to main. The one migration is built in
slice 2 so that one proposal does not carry two; the marks tables stay empty
until slice 3. `insights.catch_up` (slice 5) and Jev's `check` field (slice 4)
are not in this change: each will be added as a new command or an optional field
that a client that does not know it ignores.

## Problem

Slice 1 yields facts, claims, a brief and a spend record as pure values. Nothing
says where they live, which writes commit together, what a crash leaves, how a
person who is not the owner reads them, how a reader's place is kept, whose
approval permits sending, or how much a session may spend. Three defects in the
tree also make it unsafe to turn insights on, and must be fixed first (section
10): a queued ask answer can be edited into the agent's own words, relayed text
is stored under the local owner's name, and secrets Loom holds are sent to a
model because only shape-based masking exists.

## Decisions, with the option each one rejected

- **Cells** in the session store; the derived copy and readers' marks in the catalogue. Rejected: everything in the catalogue (history must move and delete with the session); reads that open saved sessions ([050](050-session-activity.md)). One cell for each fact and claim (not one cell for all, rewritten each part).
- **A subscription-priced target is allowed**; its budget is an estimate and says so. Rejected: excluding it (the owner's `summarize` route is expected to be one).
- **Consent names the recipient** (dialect, address, port, path, key name, Codex profile) and is asked again on any change and on every arrival. Rejected: one yes for the session; an identity with the entry's name, or without the port.
- **A queued prompt is edited as `typed`, expanded again;** more than one text block, or an ask answer, is locked. Rejected: joining blocks (today, `gateway.gleam:7504`); an author for each block (frozen `UserBlock`).
- **Every write expects a cell's sequence; "Delete insights" is one transaction.** Rejected: a `deleting` flag and steps.
- **Relayed sessions:** origins ignored (B1), and a human origin counts only if its principal is in this daemon's `access_principals`. Rejected: carrying the remote principal; a new `Origin` variant (frozen); `TriggerOrigin` (read as hostile text).
- **The copy is complete;** past a hard limit the row says "too large". Rejected: trimming (a mark was then unsafe).
- **A mark applies only to the lineage it was made on, and a brief's new facts are new** (`since`). Rejected: documenting that a return to an older branch can hide unsent cards.
- **No guess at older edited answers.** Rejected: a shape rule.

**Why `sessions.insight_heads` stays.** The feed orders every session by what is
new and what needs the reader (note 9.1) before it loads cards for the first
eight. Without heads, ordering 60 sessions needs 8 reads of `sessions.insight_cards`
(each up to 56,000 bytes, 450 KB in all, each decoding eight full views). Heads
is 3 reads of at most 14,400 bytes (43 KB) and reads only columns, never a view.
Cards cannot also be the ordering read, because they are capped at eight
sessions and 7,000 bytes each.

## 1. The session store [S2]

`api.reserved_fact_key` (`packages/runtime/src/runtime/api.gleam:3129`) gains
`insight/`. All cells are in `FactCustom`.

| Key | Contents | Writer |
|---|---|---|
| `insight/fact/<n>` | one `Fact` (`codec.fact_to_json`, `"v":1`), never changed | part batch |
| `insight/claim/<n>` | one `Claim`, never changed | part batch |
| `insight/state` | `Progress`: `ends`, `gaps`, `unseen`, `drops`, `harness`, `briefs` | part, failure, brief batches |
| `insight/spend` | `Spend{extract, brief, reserved_extract, reserved_brief}` | reserve, settle, recovery |
| `insight/brief` | the current `Brief` | brief batch |
| `insight/control` | owner's choices and the identity of the lineage and recipient | commands, recovery, lineage check |

`<n>` is six digits, zero-padded. A reader refuses a cell whose key and number
disagree, an unknown `v`, or a missing field.

`insight/control`:

```json
{"v":1,"switch":"on","recipient":{"dialect":"openai","scheme":"https","host":"inference.baseten.co","port":443,
  "path":"/v1","key_name":"BASETEN_API_KEY","profile":null},"custody":"",
 "generation":3,"lineage":5,"leaf":"<entry id>","extract_limit":514000,"brief_limit":214000}
```

| Field | Meaning |
|---|---|
| `switch` | `"on"` or `"off"`. Absent cell means off. |
| `recipient` | the recipient approved at the press, a structure of dialect, scheme, host, port, path, key name and Codex profile (section 9). No secret. |
| `custody` | the move token at that press: the op of the `Imported` custody row, or `""` for a session that never moved. |
| `generation` | starts 0; "Delete insights" adds 1. |
| `lineage` | starts 0; added to when the leaf moves to an entry that does not descend from the stored `leaf` (section 3). |
| `leaf` | the leaf entry last compared. |
| `extract_limit`, `brief_limit` | token limits (0 to 20,000,000); start values in section 9; `insights.budget` adds to them. |

**What the prefix blocks** (checked in `runtime/api.gleam`): `put_fact` (2531)
and `put_fact_expecting` (2692) refuse a reserved key; the four marking
deliveries (613, 1292, 2296, 2321) refuse it as `mark.key`; `facts` hides it
(2809, 2820). The singular `fact` (2788) does not check the reservation, but
the model's blackboard tools build every key as `agent.blackboard_prefix <>
strand <> "/" <> key` (`tools/agent.gleam:211`; `client/agency.gleam:3238-3247`),
so no argument reaches `insight/`. Not verified: that no other model-reachable
tool passes a model-chosen key to `api.fact`. The client snapshot selects only
`client/` facts and pending escalations (`client/gateway.gleam:2947-2975`), so
`insight/` is in no snapshot and cannot reach the 1,024-cell snapshot limit
(`storage/snapshot.gleam:39`). Nothing under `insight/` is sent to an agent, to
another session or into a provider request.

**Limits and cell sizes.** The JSON encoder (`core/json.gleam:360-470`) escapes
only `"`, `\` and C0 controls (at most 6 bytes for one byte) and writes all
other text as UTF-8, so a string's encoding is at most 6 times its bytes.
Slice 1 bounds text by *graphemes* (`string.length`, `validate.gleam:165-178,
504-505`; `brief.gleam:288`), which does not bound bytes (D9 adds byte caps of 4
per character). Every stored value also has a byte limit that a real value cannot
pass, so each cell has a worst case that is worked out below and held by a test
(`insight_cells_test`, which encodes the worst case of each kind with the
six-byte escape and measures it).

| What | Limit |
|---|---|
| Facts, claims per session (off the lineage included) | 1,000, 400 |
| Facts, claims one part may add | 60, 30 (D5) |
| Part ends plus gaps | 256 together (D4) |
| Fact cell | 20,480 B |
| Claim cell | 14,336 B |
| `insight/state` | 131,072 B |
| `insight/brief` | 122,880 B |
| `spend`, `control` | 1,024 B |

**The worst cases, from the limits.** A string's encoding is at most 6 times its
bytes; every sum below is of bytes of text before escaping.

- *Fact.* Text and `why` of 1,280 bytes each and a quote of 640: 3,200 bytes, 19,200
  escaped. Four entry ids (a UUID is 36 bytes; the worst case allows 64, and the decoder holds no limit on an id: the cell's size check does), at most 12 links (a
  fact links only to facts its request showed, at most 75; the same link twice is
  kept once; D9) and the fixed fields add under 1,100. A withheld fact has no text
  and `why`, and names an author instead: a name of at most 160 bytes, a
  principal of at most 128, a tool or other label of at most 128. The cell is
  20,480, and the measured worst case is 19,934.
- *Claim.* Text, quote and `accepts` quote of 640 bytes each, a name of 160 and a
  principal of 128 (an id longer than that is never known to the daemon, so no
  cell holds one): 2,208 bytes, 13,248 escaped. Two entry ids of 64 and the fixed
  fields add under 300. The measured worst case is 13,521 and the cell is 14,336
  (it was 12,288 before a name and a principal had limits).
- *State.* 256 ends and gaps with an entry id of up to 64 bytes, 1,000 facts not
  rechecked and the counters, under 80,000. The cell is 131,072.
- *Brief.* At most 32 lines (the line limit; a list of one line is never emptied,
  and 5 is under 14). A line has at most 400 characters and 1,600 bytes. A control
  character that JSON writes as six bytes is refused in a line (`line_too_long`).
  The bytes JSON writes as two are the quote, the backslash and the controls
  `\b`, `\f`, `\n`, `\r` and `\t`. A carriage return and a line feed together are
  one grapheme, so the longest a line can be written is 399 such pairs and then
  one quote grapheme holding marks up to 1,600 bytes (a three-byte mark and 399 of
  two): 400 graphemes, 1,600 bytes, **2,399 bytes written**. Nothing is longer: a
  grapheme holds at most two bytes that escape and only the pair does, so with
  `p` pairs and `q` other graphemes of one such byte the extra over 1,600 is
  `2p + q` with `p + q <= 400`, and 400 pairs hold only 800 bytes. With 12 cites
  and a standing for each, a line is 3,548 bytes; 32 lines are 113,536. The
  `since` map of 384 pairs of up to 13 bytes is 4,992; the model name of 128 bytes
  that escape to 768, the covered point and the fixed fields add 1,030.
  `insight_cells_test` encodes the worst brief: **119,558 bytes**. The
  cell is 122,880 (120 KiB), which holds it with 3,322 bytes of room (the test
  requires under 10,000), so a brief that the checks produced is never refused and
  never cut, and no line is dropped to make it fit.

The cell was 65,536 when a line could be 9,600 bytes written, and the brief held
a row of code for each open problem no line cited, with no limit on how many. The
brief now stores only the model's lines (section 8), and the cards build a row
for every open problem from the facts as they are now, so nothing needs the
stored rows and a problem is shown whether or not a line cites it.

A cell is written only through `codec.encode_part`, `encode_brief`,
`encode_state` and `encode_spend`, which check the text against its kind's size
and that it reads back as the value. A fact or claim that fails is left out and
counted (`too_long`) and the others of the part are still written. A brief or a
state that fails is refused whole: its status is `failed`. The limits above keep
every valid value inside its cell, so this refuses only what no valid value can
be. This matters because a fact left out of a part would leave a gap in the fact
numbers and could leave a link, in a later fact of the same part, pointing at a
fact that was never written. It cannot happen for an item that passed
validation: a text is held to its byte limit, an entry id is a UUID of 36 bytes
(the worst-case test allows 64), a fact has at most 12 links and every cell
holds a valid value and reads it back (the worst fact, with words, is 19,934 of
20,480 bytes, on both targets). A refusal here would mean a limit above is wrong,
and it is counted so that it shows. Extraction stops before a request when facts are at 940 or claims at 370
(status `limit`). Nothing is evicted, because a removed fact can change
another's state.

**Reading in pages.** `api.reserved_facts` (3441) lists a whole prefix and is not
used. The machine reads with `session.snapshot_reader.capture` and
`snapshot.KeyPage` (`storage/snapshot.gleam:112`; in-tree use
`client/peer_mail.gleam:1980`), at most 40 facts or 60 claims a page (40 times
20,480 and 60 times 14,336 (860,160) stay under the 1,048,576-byte cut; the brief and the state are read one cell at a time,
`snapshot.gleam:36`) and a wait of at most 5,000 ms. A failed page fails the
read, never the session.

## 2. Writes, expectations, crashes and races [S2]

Each commit is one `edit_reserved_facts` transaction (`api.gleam:3377`), applied
by `sqlite.gleam` as one `BEGIN IMMEDIATE` with one statement per write, each
checked against its expected sequence first. Cells named "exp" carry the
sequence the machine read (`None` for must-not-exist).

| Commit | Writes | Expects |
|---|---|---|
| **E** enable | `control`, plus an empty `state` **whenever it is missing**, plus a zero `spend` whenever it is missing (so also after a delete, which keeps `spend` but not `state`) | control (None or its seq), and each created cell None; a cell that exists is not touched |
| **R** reserve | `spend.reserved_<share> = R` | spend (and it must show `reserved = 0`); the machine reads `control` just before and refuses on switch, recipient, custody or generation, so a command that lands between the read and **R** is seen by the next **R**. A command that loses a race with the machine's own `control` write retries three times (an owner command is rare) |
| request | none | |
| **U** usage row | `InsertUsage` through `storage.commit`, as `auxiliary.record_request` (`auxiliary.gleam:112`) | after an attempt with `accounting.attempts > 0` |
| **P** part | new facts and claims, `state` with the end added, `spend` settled | each new key None, state (as read before the request), spend (as written by R) |
| **F** failure | `spend` settled; a second failed answer also adds a gap to `state` | spend; state for a gap |
| **B** brief | `brief`, `state` (drops, `briefs`+1), `spend` settled | brief (None or seq), state, spend |
| **S** settle alone | `spend` settled | the spend's current seq (re-read; up to 3 tries) |
| **C** command | `control` (switch, grant, lineage) | control |
| **D** delete | every fact, claim, `state`, `brief` removed; `control`: switch off, `generation`+1 | every removed key's seq, control |
| recovery, **whenever the machine starts** (a restart after a killed caller included), before any request | `spend` reservations charged and zeroed | spend |

Order inside one attempt: **R**, request, **U**, then **P**/**F**/**B**. **P**
does **not** expect `control`, so an owner's grant or switch never wastes a
paid answer; it expects `state` and `spend`, and any delete or re-enable
changes `state`'s sequence.

Settling: `used += charge; reserved_<share> = 0`, where charge is
`max(total_tokens, input + output + cache_read + cache_write)` from
`accounting.total` (`core/accounting.gleam:116`; `Usage` at `core/message.gleam:377`)
when the attempt **Settled** and its usage is complete, and never below zero:
a figure below zero counts as zero, and a complete report of zero is charged
`R`, because an answered request is never free. A report with counts that are
not marked complete is charged the larger of the counts and `R`, and one with no
counts is charged `R`. Any other outcome is charged `max(reported, R)`, unless it
is outcome A of section 9: `accounting.attempts(report) == 0`, which proves
nothing was billed (`stream.gleam:1357`: a start failure; `1516-1530`: a local
refusal that the transport proves never reached inference), or an `HttpError`
with a non-terminal 4xx status such as 429 or 408, a status line before any
stream. Those are charged 0, as section 9, decision 3 and test 5 say. A
provider status is classified from the typed error (`retry.classify`), never
from the usage, which it leaves unreported. Reported usage above `R` is charged
as reported. If the share is used up the machine stops sending. Every one of
these rules is in `session_view/insight/spend`: `settle` takes the share and the
amount from the reservation it made, and the client names only the outcome
(`Answered`, `Rejected`, `Lost`) and the report.

What a crash or race leaves:

| Event | Store | Result |
|---|---|---|
| dies before **R** | nothing | the part is read again |
| dies after **R** (before, during, after the request, or between **U** and **P**) | `reserved > 0`, maybe a usage row | recovery at the next machine start charges `R` and zeroes it; the part is requested again and charged again |
| dies inside **P**, **F**, **B** | nothing (one transaction) | as above |
| dies after **P** before the copy write | part stored, spend settled | open rewrites the copy; nothing repeats |
| two machines, or a stale one | its **P** finds `state` moved | `RaceLost`: nothing stored, **S** charges it |
| switch off during a request | the part is stored (**P** does not expect control), so cards can appear a few seconds after the owner turns insights off; the tab says so | the next **R** reads `switch = off` and sends nothing |
| recipient changed or session moved during a request | the request was sent and cannot be recalled; **P** stores its part | **R** compares recipient and custody and refuses; no retry starts |
| grant during a request | none | **R** after it re-reads control |
| delete during a request | **D** removed `state`, so **P** loses | **S** charges the request; `spend` was kept |
| delete then enable during a request | new `state` has a new sequence | **P** loses; **S** |
| move during a request | the move stops the slot, so the process ends | the file carries `reserved > 0`; the receiving daemon's recovery charges it |
| **R** loses to a command | no reservation made | no request; the machine re-reads |
| **S** itself loses 3 times | spend still shows the reservation | recovery charges it at the next machine start |
| dies during **D** | nothing of it (one transaction) | none |
| dies after **D** before the catalogue cleanup | store is clean; copy and marks of the old generation remain | `insights.delete` always runs the cleanup, so a retry finishes it; until then the copy shows the old view, and the open's reconcile replaces it |

**The budget is never undercounted where a cap is sent and enforced**: every
path charges at least the largest amount the provider could bill (section 9
gives the bound and where it does not hold). Recovery runs at every machine start, before any request;
then no request is in flight, since one machine owns a session.

**No part is stored twice or skipped.** A part's end is added only in **P** (or
a gap in **F**), which carries the `state` sequence and expects each new fact
number to be absent; a repeated part loses `RaceLost`, and the machine
re-derives the next part from the stored ends. Fact numbers come from the store
(`KeyPage`), never from memory.

## 3. Coverage and the lineage counter [S2]

Coverage is `Progress.ends` and the ends of `gaps` (`progress.all_ends`): the
newest lineage record that ends a stored part, and nothing after it is read
(`coverage.covered_through`). A rewind into a stored part reads that part again
and a fact can repeat; there is no rewind rule.

**Lineage counter.** Seqs are comparable across branches, so a mark made on one
branch can sit above cards on another that the reader was never sent. Whenever
the machine wakes (a commit hint, an open, before any copy write) it compares
the leaf with `control.leaf` using the id set of the lineage walk it already
makes (the walk, including entries insights skip: D8). If the stored leaf is on
the new lineage the leaf only extended, and the machine stores the new leaf; if
not, one **C** commit adds 1 to `lineage` and stores the leaf.

I chose the counter over storing the covered entry id in each mark and testing
that it is on the lineage: that needs the lineage's ids in the copy (about 40
bytes a record) or opening the session, so a saved session could never validate.
The cost: after any rewind every reader's marks stop applying until their next
press ("Not caught up yet"); nothing is hidden.

**A lineage walk that is cut short** (`record.lineage` stops at a missing parent
or a loop; D8 makes it say so) is not a lineage. The machine then **extracts
nothing, writes no brief and no copy, never raises the counter, and shows the
status `failed`** with the words "this session's history is incomplete; insights
resume when it is whole". It recovers by itself when a later walk is complete.
(Without this, coverage would seem to move back, old records would be read again
and new facts would appear below a mark with no counter change.) All views at one
`(generation, lineage)` are on lineages that are chains: each leaf descends from the
previous, so a mark made at that counter covers a prefix of every later lineage at
that counter (section 8).

## 4. Delete insights, delete session, move [S2]

**"Delete insights"** is one transaction **D**: the machine collects keys in
pages with their sequences (section 1), then removes every `insight/fact/`,
`insight/claim/`, `state` and `brief` and rewrites `control` with the switch off
and `generation + 1`, expecting each seq and the control's. `spend` is kept, so
deleting does not reset the budget. **Limits checked:** the writer has no cap on
writes in a transaction (none found in `runtime/writer.gleam:378` or
`storage/sqlite.gleam`); each write is one SQL statement of four bound
variables, so no SQLite variable limit applies; at most about 1,404 writes and
1,404 expectation reads run inside the writer's `BEGIN IMMEDIATE` (not
measured; a few tens of milliseconds is expected). A `RaceLost` re-reads and
retries twice, then answers `conflict`. **A session with no cells** (never
switched on) has nothing to remove and succeeds. After **D** the registry runs
one command that writes a stub copy row of the new generation (status `off`),
deletes everyone's caught-up and line marks and returns; the reply to
`insights.delete` follows it. The handler is a new peer command on the Agency
(`InsightErase`), not the machine, so it works with the development flag off
and with no route.

**Deleting the session** removes its store and the cells with it. The catalogue
statements go in `catalogue.delete` (`storage/catalogue.gleam:3040-3110`),
after `delete_session_attention` (3102) and before `delete_registration`:
marks, caught-up rows, copy. Foreign keys are enforced, so a missed delete
fails the removal. A session in `Moving` or `Moved` custody is refused first.

**Moving.** `session_move` copies the whole store file (`size_limit` 268,435,456,
`session_move.gleam:58`), so every `insight/` cell and the spend travel (cells
at their caps are about 26.5 MB (1,000 facts of 20,480, 400 claims of 14,336, a brief of 122,880 and a state of 131,072: 26.47 MB), inside it; typical 1 to 2 MB). The copy row and
marks do not. **Copies left behind:** `catalogue.finish_move` (1560) deletes the
session's copy, caught-up and line marks in its transaction, so the source
daemon stops showing insights for a session it gave away, and an import (new
here, or returning after a move away) clears them too, so a session that comes
back inherits nothing. A copy write for a session whose custody is `Moved` is
refused (section 5). The receiving daemon
rebuilds the copy at open, applies its own flag, its own `summarize` route, and
asks for a new approval (section 9).

## 5. Catalogue version 25 [S2]

`catalogue.migrations` gains `#(25, catalogue_insights_schema.schema)` from
`packages/storage/sql/catalogue_insights.sql`; `current_version` becomes 25
(`storage/catalogue.gleam:316,341-345`); `make gen-sql` regenerates the queries
(`storage/sql/catalogue.sql`). The migration creates empty tables and reads no
store.

```sql
-- Catalogue v25: the saved copy of a session's insights, each reader's place,
-- and each reader's marks on lines (protocol-change/135).
CREATE TABLE catalogue_insight_copies(
  session_id TEXT NOT NULL PRIMARY KEY REFERENCES catalogue_sessions(session_id),
  generation INTEGER NOT NULL CHECK(generation >= 0 AND generation <= 2147483647),
  lineage INTEGER NOT NULL CHECK(lineage >= 0 AND lineage <= 2147483647),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  nonce TEXT NOT NULL DEFAULT (lower(hex(randomblob(16)))) CHECK(length(nonce) = 32),
  status TEXT NOT NULL CHECK(status IN ('current', 'behind', 'working', 'off',
    'no_route', 'consent', 'budget', 'limit', 'failed', 'too_large', 'not_read')),
  covers_entry TEXT, covers_seq INTEGER CHECK(covers_seq IS NULL OR covers_seq >= 0),
  covers_at INTEGER,
  brief_no INTEGER CHECK(brief_no IS NULL OR brief_no >= 1),
  newer_records INTEGER NOT NULL CHECK(newer_records >= 0),
  records_at INTEGER NOT NULL,
  model TEXT CHECK(model IS NULL OR length(CAST(model AS BLOB)) BETWEEN 1 AND 128),
  written_at INTEGER NOT NULL,
  cards TEXT NOT NULL CHECK(length(CAST(cards AS BLOB)) <= 98304),
  view TEXT NOT NULL CHECK(length(CAST(view AS BLOB)) <= 10485760),
  -- SQLite accepts a table constraint only after the last column, so this check
  -- sits here and not beside the columns it constrains.
  CHECK((covers_entry IS NULL) = (covers_seq IS NULL)
    AND (covers_seq IS NULL) = (covers_at IS NULL)
    AND (covers_seq IS NULL) = (brief_no IS NULL))
);
CREATE TABLE catalogue_insight_caught_up(
  session_id TEXT NOT NULL REFERENCES catalogue_sessions(session_id),
  principal_id TEXT NOT NULL REFERENCES access_principals(principal_id),
  generation INTEGER NOT NULL CHECK(generation >= 0 AND generation <= 2147483647),
  lineage INTEGER NOT NULL CHECK(lineage >= 0 AND lineage <= 2147483647),
  seq INTEGER NOT NULL CHECK(seq >= 0),
  brief INTEGER NOT NULL CHECK(brief >= 1),
  at INTEGER NOT NULL,
  pressed_at INTEGER NOT NULL,
  PRIMARY KEY(session_id, principal_id)
);
CREATE TABLE catalogue_insight_marks(
  session_id TEXT NOT NULL REFERENCES catalogue_sessions(session_id),
  principal_id TEXT NOT NULL REFERENCES access_principals(principal_id),
  card_id TEXT NOT NULL CHECK(length(CAST(card_id AS BLOB)) BETWEEN 1 AND 64),
  generation INTEGER NOT NULL CHECK(generation >= 0 AND generation <= 2147483647),
  mark TEXT NOT NULL CHECK(mark IN ('useful', 'noise', 'wrong')),
  marked_at INTEGER NOT NULL,
  PRIMARY KEY(session_id, principal_id, card_id)
);
```

| Column | Meaning |
|---|---|
| `generation`, `lineage` | the cell's values when the row was written |
| `revision` | 1 on insert, +1 on each accepted update; it restarts after a row is removed, so the `view` token also carries the `nonce` |
| `nonce` | 32 hex digits made when the row is inserted (`DEFAULT (lower(hex(randomblob(16))))`) and never changed by an update; the last part of the `view` token `<generation>.<lineage>.<revision>.<nonce>` |
| `status` | the machine's status (section 7); `off` also stands for deleted |
| `covers_*`, `brief_no` | the brief's own stored point and its number; all null together when there is no brief or its entry is off the lineage |
| `newer_records`, `records_at` | records after `covers_seq` at the last write, and when counted |
| `cards` | one entry for each card the view can draw: `[kind, pos, since, at]` (`since` is the line's, 0 for other cards) (kind `l` brief line, `o` open row, `w` open row whose text was withheld, `c` claim, `a` answer, `g` gap); at most 1,922 entries of about 32 bytes. It lets the heads read count what is new for any mark without reading `view` |
| `view` | the projection of section 6, at most 10 MiB; **never trimmed** |

Statements:

```sql
-- set_insight_copy: a write from an older (generation, lineage) is ignored.
INSERT INTO catalogue_insight_copies(session_id, generation, lineage, revision, status,
  covers_entry, covers_seq, covers_at, brief_no, newer_records, records_at, model,
  written_at, cards, view)
VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
ON CONFLICT(session_id) DO UPDATE SET generation = excluded.generation,
  lineage = excluded.lineage, revision = catalogue_insight_copies.revision + 1,
  status = excluded.status, covers_entry = excluded.covers_entry,
  covers_seq = excluded.covers_seq, covers_at = excluded.covers_at,
  brief_no = excluded.brief_no, newer_records = excluded.newer_records,
  records_at = excluded.records_at, model = excluded.model,
  written_at = excluded.written_at, cards = excluded.cards, view = excluded.view
WHERE (excluded.generation, excluded.lineage) >=
      (catalogue_insight_copies.generation, catalogue_insight_copies.lineage)
RETURNING revision;
-- RETURNING answers the stored revision, and no row when the guard refused the
-- write, which is how the caller tells a written copy from a stale one.

-- set_insight_caught_up: never moves a mark back within a (generation, lineage).
INSERT INTO catalogue_insight_caught_up(session_id, principal_id, generation, lineage,
  seq, brief, at, pressed_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
ON CONFLICT(session_id, principal_id) DO UPDATE SET generation = excluded.generation,
  lineage = excluded.lineage, seq = excluded.seq, brief = excluded.brief,
  at = excluded.at, pressed_at = excluded.pressed_at
WHERE (excluded.generation, excluded.lineage) > (generation, lineage)
   OR ((excluded.generation, excluded.lineage) = (generation, lineage)
       AND excluded.seq >= seq AND excluded.brief >= brief
       AND (excluded.seq > seq OR excluded.brief > brief))
RETURNING seq;
-- No row back means the guard refused the write: the stored mark already covers
-- the request (`no_change`).

-- set_insight_mark replaces the same reader's mark on the same card;
-- delete_insight_mark removes it (the mark "clear").
```

and keyed reads `insight_copy_columns` (every column except `cards` and `view`),
`insight_copy_cards` (one `cards`; a head is the two reads), `insight_copy_press`
(only `generation`, `lineage`, `revision`, `covers_seq`, `covers_at`, `brief_no`,
for a press), `insight_copy_view` (one `view`; the registry returns the raw text
and the caller decodes it, as [122](122-attention-catalogue-summary.md)'s reads
do), `insight_caught_up_for`, `insight_marks_for` (its limit, 2,000, is a
parameter), and `delete_insight_copy`, `delete_insight_caught_up`,
`delete_insight_marks` (each by session). Delete order in `catalogue.delete`:
marks, caught-up, copy; the same three in `finish_move`, and in an import,
whether the session is new here or returns after a move away (a repeat of the
same import changes nothing, since the rebuilt copy may already exist, and
`abort_move` removes nothing). `finish_move` and import clear the rows
unconditionally, and the registry's copy writes and `insights.delete` cleanup
(`insights.erase`) read the session's custody in their own transaction and
answer `moved_away` for a session whose custody is `Moved`, so a write that
was queued before the move finished cannot put a row back for a session this
daemon gave away. A session that is only `Moving` still takes writes, because
an abort returns it.

**Caught-up `at`.** The stored `at` is the time of the record at the stored
`seq`, never a clock reading. When the stored `seq` is the copy's `covers_seq`
it is the copy's own `covers_at`, which also wins over an older mark at the same
record, when the row changes, because the copy is the one place that knows that
record's time (a press that changes nothing writes nothing). When the stored
`seq` is the reader's old `seq` (the press only raised the brief), the old `at`
stays. Otherwise the press's `at` is used, which is the `at` of the `mark_to` the
reader's reply carried (section 7): the daemon puts the time of record `seq` in
`mark_to`, and the reader sends `mark_to` back whole. The reader can forge it, so
the stored value is the lesser of the press's `at` and the copy's `covers_at`:
a mark is never labelled later than the newest covered record. `pressed_at` is
the clock reading.

**Who writes.** The machine writes the copy after each **P**, **B**, **C** and at
open, through a fire-and-forget registry command `RecordInsightCopy` that
carries the already-encoded `view` and `cards` (encoding and decoding happen in
the machine and the reader, never in the registry's turn; the registry runs one
upsert). The stub row is written by the delete command; marks and caught-up rows
by the registry from the two commands of section 7. Rules for the writers:

- **What the machine knows.** `RecordInsightCopy` is fire-and-forget, so the
  machine gets no reply and cannot wait for a write to be applied before it
  sends the next. It sends its copies in the order it made them, and the
  registry applies them in the order it receives them from that one sender. The
  machine knows what it sent and when. It cannot know whether a copy was written,
  was older than the row, was refused or failed, so it does nothing in answer to
  one: the next copy it sends supersedes the last, and the open's reconcile
  rewrites the copy whatever was lost. The machine is stopped before a session
  is deleted or begins to move, so it sends nothing across those events; a write
  that was already in the registry's mailbox is the case the custody refusal
  above covers. The rule that one write is outstanding at a time cannot be kept
  with a fire-and-forget command, and is not a rule.
- **What the registry does.** It validates every value that has a CHECK, and
  every integer that must fit SQLite's, before it writes. A value it would
  refuse is named (`invalid`, with the field), never changed or dropped, and the
  bad copy is not stored. For any bad value except the generation or lineage,
  the same call replaces the row with a valid copy of status `failed` at the
  same `(generation, lineage)`: no covers, no model, `newer_records` 0, empty
  cards and view, the copy's own times (0 for a time that does not fit 64 bits),
  through the same custody check and guard, in one transaction, so there is no
  second write for anyone to make and the old row cannot go on looking current.
  `invalid` also says what became of that copy (written, older, moved away, no
  such session, failed) for the log. For a bad generation or lineage there is no
  point to write at, so nothing is written and the log is the only trace. A copy
  over the size limits is not invalid: it is stored as `too_large`. An I/O error
  is accepted lag: the copy is behind until the next write or the open's
  reconcile, which `written_at` and `records_at` show.
- The registry logs the outcome of every copy write except `written` and
  `too_large` (`stale`, `no_such_session`, `moved_away`, `invalid` and a
  storage error), so a refused or lost write is never silent.

**When the copy is behind.** It is written after the store commits, so it lags
(`written_at`, `records_at` tell by how much). Open reconciles as
[122](122-attention-catalogue-summary.md) does: it rebuilds the view from the
cells and rewrites the row whether or not it differs; an open that cannot read
its cells keeps the old row and opens. Reads never repair. The
`(generation, lineage)` guard is what keeps a late write after a deletion or a
rewind from replacing a newer row.

**The view token never repeats.** `revision` is 1 on insert, so a row that was
removed (the session was deleted and imported again, or moved away and taken
back) and written again counts from 1 at the same `(generation, lineage)`, and
`<generation>.<lineage>.<revision>` alone can name two different copies. A rule
for the read ("the cursor's card exists") would not stop that: a reader could be
served pages of two copies, and the mark of the last page, which is capped at the
copy but not at what was sent, could then cover cards that were never delivered
(this corrects an earlier sentence here that said a repeated token could not
mark an unsent card as read; it could). So each copy row has a `nonce`, 16
random bytes in hex made by the column's default when the row is inserted and
never changed by an update. The view token is
`<generation>.<lineage>.<revision>.<nonce>`; a page request is valid only if all
four parts equal the stored row's, else `stale_view`, so a page of one copy can
never continue another. A removed and rewritten row has a new nonce (the chance
of equal nonces for one session is 2^-128). A counter in a row that is never
removed would be exact, but needs a fourth table, an extra statement for every
write and revision numbers that are no longer small.

**The exact token.** `<generation>.<lineage>.<revision>.<nonce>`: three decimal
numbers and then the nonce, separated by single dots. Each number is written
with digits only, no sign, no leading zero and no space; `0` itself is allowed
where its column allows it (`generation` and `lineage`, not `revision`, which
starts at 1). `generation` and `lineage` are at most 2147483647 (10 digits each);
`revision` is at most 9223372036854775807 (19 digits, the largest integer
SQLite holds; a revision of that size would need 2^63 accepted writes). The
nonce is exactly 32 lower-case hex digits (`0-9a-f`). Anything else is
`bad_request`, before any lookup. The longest token is therefore
10 + 1 + 10 + 1 + 19 + 1 + 32 = **74 bytes**. Each piece protects one thing:
`generation` and `lineage` keep a late write from an older point from standing
in for a newer one (the guard of section 4); `revision` tells a page that the
row changed since the read began, so the app does not splice two versions of
the same copy; the `nonce` tells a row that was removed and written again from
the one the reader saw, when the other three parts are equal.

**The page cursor.** The `next` of a cards page is `<token>:<card id>`: the
token of the read it belongs to, a colon and the id of the last card sent. A
card id is at most 64 bytes (the column's limit), so the longest cursor is
74 + 1 + 64 = **139 bytes**, and `after` is accepted up to 139 bytes (the 128
this proposal first said would refuse a cursor the daemon itself made). A cursor
whose token is not the stored row's in all four parts is `stale_view`; one that
is not of this form is `bad_request`. The facts cursor is a number and is
shorter.

**The press and the mark check the nonce too.** A press and a mark of a line
carry the nonce of the view they were made from, and the registry judges it in
the same transaction as the point: the stored copy must have the same
`generation`, `lineage` and `nonce`, else the press is skipped as `stale_view`
and the mark is refused as `stale_view`. This is the same check for both, in
one function, since a card id and a sequence repeat across copies and a mark
made for a row that was removed and written again would otherwise land on a
different copy. The `revision` is not compared, because an older view of the
same row is still that row, and a press is capped at the copy anyway (section
8). A nonce that is not 32 lower-case hex digits is a value the table would
refuse, named as `nonce`. The clear of a mark takes the same check.

**A restored catalogue file.** If the catalogue file is restored from a backup,
a row can come back with an older `nonce` and `revision` than the daemon last
served. The file cannot be replaced under a running daemon, so a restore means a
daemon start, and the daemon's `epoch` is new at each start: it is 32 random
bytes made when the registry starts (`start_registry` in
`packages/client/src/client/daemon/root.gleam`, `random_hex`) and compared by
`epoch` in `packages/client/src/client/daemon/server.gleam` on every command, so
every request a reader made before the start is `stale_epoch` and the reader
reads again. A view from before the restore that is sent again with the new
epoch is judged like any other: if its nonce is not the restored row's it is
`stale_view`. The remaining limit is a view of a row that the backup also held
(same point, same nonce, a newer revision before the backup): it is accepted,
since the revision is not compared, and the press it carries is capped at the
copy. Nothing in the file tells the daemon that the row went back in time, so the
reader may see the older copy and a mark that is older than its view.

## 6. What the copy holds [S2 projection, S3 cards]

The copy holds everything the cards need (note 4.7) and records what it left
out. Cards are not stored; the daemon builds them at read time (D6) from the
`view` and the reader's mark, because a card's age depends on the mark.

```json
{"v":1,"brief":{"number":12,"at":1790000000000,"covers":{"entry":"…","seq":7312,"at":1790000000000},
  "model":"baseten/glm-5.2","lines":[{"id":"b1790000000000.w1","section":"where","text":"…","kind":"milestone",
  "pos":7290,"since":11,"at":1789999000000,"cites":[41,52],"changed":"no"}],
  "since":[[41,9],[52,11]]},
 "cited":[{"n":52,"kind":"milestone","quote":"…"}],
 "open":[{"n":41,"kind":"caveat","pos":7001,"at":1789990000000,"text":"…","why":null,"withheld":null,
  "quote":"…","standing":"claimed_closed","by":52,"unseen_since":null}],
 "claims":[{"n":7,"principal":"…","name":"Alice","act":"approved","text":"…","message":"<entry id>",
  "pos":7100,"at":1789995000000,"quote":"…","accepts":{"entry":"…","quote":"…"}}],
 "answers":[{"ask":"ask-0123456789","principal":"…","name":"Alice","question":"…","answer":"…",
  "pos":7200,"at":1789996000000}],
 "gaps":[{"from_seq":7000,"to_seq":7100,"at":1789994000000}],
 "harness":{"failed_responses":69,"continues_after_failure":11},
 "budget":{"extract_used":120000,"extract_limit":514000,"brief_used":30000,"brief_limit":214000,"basis":"estimate"}}
```

- Every string is a model's, a tool's or a person's text and is data. Each is
  clipped to 1,600 encoded bytes when written, with the names of the clipped
  fields listed. A clipped text is not an omitted item: opening the card loads
  the source.
- **`pos`** is a store sequence: a line's is the newest of its cited facts'
  positions; a fact's position, an open row's included, is the newest record among
  its own cites, the cites of every fact on the lineage that links to it directly
  (any rel or basis, a settler that a later fact replaced included), and the cites
  of every fact that has a `corrects` link to one of those, so a reopened blocker
  is new again and a position cannot move back while a lineage grows; a claim's
  and an answer's is their message's; a gap's is its `to_seq`.
- **`since`** (the brief's map and each model line's) is section 8's: the brief
  carries `since: [[fact, brief number], ...]` for every fact a line cites
  (at most 384), the standing each line already stores (`Line.states`) is what is
  compared, and a line's `since` is the largest over its cites. The brief's
  `number` is for `since`; a line's `id` uses the brief's `at`
  (`b<at>.<section letter><index>`, the name the cards branch uses), so a mark on a
  line stays with the brief that was marked. Every stored line is one the model
  wrote: the brief stores no row that code added. An open problem's row is built
  by the cards from the facts that are open now, and has no `since`.
- **`cited`** holds the kind and the quote of each fact a line cites that is not an
  open row (at most 384, each quote clipped to 1,600 bytes, about 0.75 MB at the
  most), so a saved session can open the sources of a line from the copy. Settled
  and older facts that no line cites are not in the copy; a resident session
  reads them (`section: "facts"`).
- **Answers** are built from the stored ask (`core/attention.Ask`,
  `Answered(at, Answer(values, by))`) and the **newest** record on the lineage
  that is exactly the delivery of that answer: a message from a human origin
  whose principal equals the stored `by`, with one text block equal byte for byte
  to `attention_answer.prompt_text(ask, values)` (131) and nothing else (the
  daemon delivers one block; another block, an attachment or an expanded skill
  is refused). It is taken from the same record list that claims use, so an
  origin ignored for claims (section 10b) is ignored here. The stored values must
  pass `attention_answer.check`, and the ask's id must have the shape of an ask
  id. Only an ask made on the lineage's strand and routed to the owner counts
  (`asked.of(asks, records, strand:)`); a sub-agent's ask and a strand-routed ask
  give no row and are in neither count, so **answers on other strands are not
  covered until insights read those strands**. An id that two asks share, on any
  strand, is never credited: an answered ask with it is counted unmatched once,
  an open one open once. Anything else, a look-alike included, gives no row and
  is counted as unmatched without a reason (`session_view/insight/asked`).
  `question` and `answer` are the questions and the answers, each numbered as
  the prompt numbers them; every mandatory line break of Unicode in them is a
  newline before the indent, and a client must keep leading spaces (`white-space:
  pre-wrap`). "Newest" chooses between messages that match what the record
  holds: when two people answer at once the row shows what the record says, not
  necessarily the last prompt the agent read. The caller passes D8's
  `lineage(entries, leaf, known).records`, with the same `known` it gives
  `assemble.Stored` (10b: `assemble` leaves out an answer whose principal is not
  in it, even one that `asked.of` chose), never calls this when the walk is cut
  short, passes no human origins for a relayed session, and never falls back to
  the stored answer. **Limit:** a later change to `prompt_text` or `check` stops
  older answers matching; they go missing and are counted.
- **An answer cut short.** An extraction or brief answer whose
  `Answer.stop_reason` is `Length` (`auxiliary.gleam:56-70`) is not parsed and
  not retried (it would be cut again); it is a gap with the fixed words "the
  answer was cut short by the output limit", charged as reported.

**The copy is complete, and its size.** Worst case, from the limits above and
1,600-byte clips (counting the 400-byte fields of each item):

| Part | Count | Item | Bytes |
|---|---|---|---|
| open rows | 1,000 (all facts open) | text, why, quote | 5,200 each: 5.2 MB |
| claims | 400 | text, quote, accepts | 5,500 each: 2.2 MB |
| answers | 232 (`max_open_asks` 32 + `max_settled` 200, `core/attention.gleam`) | question, answer | 3,800 each: 0.9 MB |
| gaps, harness, budget | 256 | | 0.03 MB |
| brief | 1 | 32 lines (at most the cell, 122,880 bytes) | 0.123 MB |
| cited non-open facts | 384 | kind, quote | 1,900 each: 0.7 MB |
| **worst case** | | | **9.2 MB** (9.16) |

A long session saves about 100 facts: roughly 30 open rows at 1.2 KB, 20 claims
at 1 KB, a few answers and a brief of 6 to 10 KB, **about 70 to 80 KB**. The
hard limit is **10 MiB** (the column's check). It is above the worst case, so a
valid session cannot reach it. If it is ever exceeded the machine does not write
a partial copy: it writes a row of status `too_large`, empty `view`, empty
`cards`, no `covers_*`. Opening the session does not help, because cards come from
the copy even for a running session. The app says "This session's insights are
too large to show. You can delete them to start again, or read the transcript."
(`insights.delete`, section 4); no card and no `mark_to` is sent. A `cards`
column over 96 KiB (at most 61.5 KB by the limits) is also `too_large`, never a
failed or silent write: the machine checks both sizes before the upsert. Costs of a large row: one SQLite write of the whole row
for each part and brief (typical 80 KB, sub-millisecond; the worst case is about 2,500 pages, past the
default WAL checkpoint, so the registry's turn pays one, **not measured**; while
it runs, authority checks and opens wait their 5,000 ms and then answer
`unavailable`; slice 2 measures it and, if one write takes over 250 ms, lowers the
hard limit and the clip (400-byte texts, 3.4 MB worst case) before shipping);
the registry's turn is one upsert, since the binary is passed
by reference and encoding stays in the machine; heads never read `view` (24
heads rows read at most 24 `cards` columns of 96 KiB, 2.4 MB worst, typical 5
KB); `sessions.insight_cards` reads one `view` at a time and builds each row's
7,000 bytes before it reads the next, so peak memory is one view (10 MiB), not
eight. 

## 7. Reads and commands [S2 for the three owner commands, S3 for the rest]

Envelope as [050](050-session-activity.md): `{"v":2,"id":N,"cmd":…,"body":…}`;
the reply repeats the command as its event (`within_frame`,
`client/daemon/server.gleam:7885`). `session` is a canonical id of at most 64
bytes (`protocol.attention_session`, `protocol.gleam:2033`); `epoch` at most 256
bytes. A refusal has a fixed code and fixed words (`server.Refused`, 4720).

**Order of checks, every command:** (1) decode: a missing or mistyped field, an
over-long string, a duplicate or non-canonical id, an unknown enum value is
`bad_request`; (2) `epoch` (`server.epoch`, 3734): `stale_epoch`; (3) the flag:
with `[insights] development` off every command except `insights.delete` and
`insights.switch` with `"off"` answers `unavailable` ("insights are not enabled
on this daemon"); (4) authority read now from the registry
(`manager.session_authority`, `manager.gleam:2182`; `server.authorized`, 3742),
never from the request: a session not held or not existing is `not_found` for a
single-session command and **left out** of a many-session reply, so the two are
never told apart; held at too low a role is `forbidden`; (5) the work.

| Command | Owner | Operator | Observer | Not holding |
|---|---|---|---|---|
| `sessions.insights`, `insights.source` | yes | yes | yes | `not_found` |
| `sessions.insight_heads`, `sessions.insight_cards` | yes | yes | yes | left out |
| `insights.caught_up`, `insights.mark` (own marks) | yes | yes | yes | left out / `not_found` |
| `insights.switch`, `insights.delete`, `insights.budget` | yes | `forbidden` | `forbidden` | `not_found` |

An observer sees what the session's own transcript shows. Nobody sees another
person's marks. The four reads share one allowance per credential, 12 in 4,000
ms (`ui_sessions.reserve_brief_read` is the model, 837; `InsightReads`);
exhausted, they answer `unavailable` with "Insights were read a moment ago; try
again shortly." (as `brief_door.busy_words`). Reads of the catalogue go through the registry (`manager.attention_for` is the model, 3233: a call with a 5,000 ms wait): the registry runs the SQL and returns the raw columns or the raw `view` text, and **the caller decodes and parses**, as 122's reads do, so no encoding or parsing happens in the registry's turn. Authority is `held` (7989).

### Enums, and what a client does with a value it does not know

A reply may add values later; a request with an unknown value is `bad_request`.

| Field | Values | Client treats an unknown value as |
|---|---|---|
| `status` | `current behind working off no_route consent budget limit failed too_large not_read` | `not_read`, no cards from the row |
| `group` | `waiting where results choices changes people counted` | a group "Other" after the known ones |
| `kind` | `status decision result change milestone blocker caveat event progress asked chose approved limited ruled_out corrected answered gap count waiting` | "Note" |
| `source` | `brief fact claim answer quote gap harness` | no sources to open |
| `age` | `new before unmarked` | `unmarked` |
| `from` (author) | `reader other` | `other` |
| `basis` (budget) | `enforced estimate` | `estimate` |
| fact `state` | `current settled_by claimed_settled_by reopened` | `current` |
| `newer` | `exact at_least` | `at_least` |
| request `mark` | `useful noise wrong clear` | `bad_request` |
| request `switch` | `on off` | `bad_request` |
| request `grant` | `standard` | `bad_request` |
| error `code` | those of this change and of 050 | a failure with the words sent |

`newer` is `exact` for the stopped statuses (`off no_route consent budget limit
failed too_large`) and `at_least` otherwise.

**Card ids** (at most 64 bytes of letters, digits, `.`, `:`, `-`): a brief line
`b<at>.<section letter><index>` (`w d r o c`; `at` is the brief's `at`); an open row `f<n>`; a claim
`c<n>`; an answer `a:<ask id>`; a gap `g<to_seq>`; a count `h:failed` or
`h:continues`. A mark on a brief line stays with that brief.

### `sessions.insights` [S3]

```json
{"v":2,"id":1,"cmd":"sessions.insights","body":{"session":"<id>","epoch":"…",
 "section":"cards","after":"<cursor>"}}
```

`section` is `"cards"` (default) or `"facts"`; `after` is at most 139 bytes (a
token of 74 bytes, a colon and a card id of 64; section 5), the `next` of the
previous reply of the same section.

`"cards"` is served from the copy for every session. Reply:

```json
{"insights":{"session":"<id>","view":"3.5.41.n","status":"behind","model":"baseten/glm-5.2",
 "recipient":{"dialect":"openai","host":"inference.baseten.co","port":443,"path":"/v1",
              "key_name":"BASETEN_API_KEY","profile":null,"model":"glm-5.2",
              "words":"…","approved":"yes"},
 "written_at":1790000000000,"records_at":1790000000000,
 "covers_to":{"seq":7312,"at":1790000000000},"newer_records":14,"newer":"exact",
 "budget":{"extract_used":120000,"extract_limit":514000,"brief_used":30000,"brief_limit":214000,"basis":"estimate"},
 "harness":{"failed_responses":69,"continues_after_failure":11},
 "caught_up":{"seq":7204,"at":1789990000000},
 "mark_to":{"seq":7312,"brief":12,"at":1790000000000},
 "cards":[{"id":"b1790000000000.r2","group":"results","kind":"milestone","seq":7290,"at":1789999000000,
           "age":"new","source":"brief","text":"…","quote":null,"by":null,"refs":["f41"],
           "changed":"no","my_mark":"useful","clipped":[]}],
 "refs":{"facts":[],"claims":[],"answers":[]},"next":null}}
```

| Field | Meaning |
|---|---|
| `view` | `<generation>.<lineage>.<revision>.<nonce>` (the examples below abbreviate the nonce as `n`); every page of one read has the same one, and a page is valid only against a row whose token is the same in all four parts |
| `recipient` | the fields of section 9, the model, `words` (fixed text naming the model too), and whether the stored approval is for it (`approved`: `yes`, `no`, `none`); no secret |
| `budget.basis` | `estimate` for a target that cannot be sent an output cap (section 9) |
| `caught_up` | this reader's mark at the copy's `(generation, lineage)`, else null |
| `mark_reset` | `"rewind"` when the reader has a stored mark of this generation whose lineage differs from the copy's, so the app can say why it is "Not caught up yet"; else absent |
| `mark_to` | present only when section 8's rule holds: the covered `seq`, the brief number, and `at`, the time of the record at `seq` (the same value as `covers_to.at` of this reply). The press sends it back whole |
| `cards[].age` | `new`, `before` or `unmarked` (no valid mark: no count is shown) |
| `cards[].my_mark` | the reader's own line mark or null |
| `refs` | at most 4 facts, claims, answers for each card (`refs_more` says more) |

Each page is built to fit: the daemon counts the header (at most 2,000 bytes),
then adds one card with its references at a time, and stops before the body
would pass **56,000** bytes. **Proof that the largest reply fits:** each text is
at most 1,600 encoded bytes; a card has at most three (5,400 with fields); at
most four references of three texts each (5,500 each, 22,000); one card with
all its references is at most 27,400 bytes, so with the header it is under
56,000 and no page is empty; the frame adds an envelope of about 200 bytes: at
most 56,200, under 60,000. `within_frame` stays as a guard. A page boundary
never splits a card from its references.

`"facts"` serves the folds "Settled" and "All saved facts" and is **resident
only** (the copy holds no settled or older facts; saved: `not_resident`, "open
the session to read its older facts"). Eight facts a page, newest first, at most
44,000 bytes, with `next` the last number. It runs as a read-only Agency command
that reads one `KeyPage` of at most 40 facts and `state`, and may delay that
session's other peer commands for that time (not measured).

Refusals: `bad_request`, `stale_epoch`, `unavailable`, `not_found`,
`not_resident`, `stale_view` (the `after` is from another view or section),
`metadata_too_large` (unreachable; kept as a guard).

### `sessions.insight_heads` [S3]

`{"sessions":["<id>", …],"epoch":"…"}`, 1 to 24 distinct canonical ids
(`protocol.activity_sessions`, 2000: `bad_request` before authorization). Not
held: left out. Reads columns only, and asks no session.

```json
{"heads":[{"session":"<id>","status":"behind","covers_to":{"seq":7312,"at":1790000000000},
 "newer_records":14,"newer":"exact","records_at":1790000000000,"written_at":1790000000000,
 "mark":{"seq":7204,"brief":11,"at":1789990000000},"new_cards":3,"newest_card_at":1789999000000,
 "open_rows":2,"may_wait":"yes","gaps":0}]}
```

No row means `not_read`; the switch off is `off`. `new_cards` and `mark` are
null **when the reader has no valid mark**: no new count is shown without one.
Counts come from the `cards` column: a card is new when `pos > mark.seq` or
`since > mark.brief` (the marks' rule, section 8); `open_rows`, `may_wait` and
`gaps` count entries of kinds `o`/`w`, `w` and `g`. A row is at most 600 bytes;
24 rows at most 14,400.

### `sessions.insight_cards` [S3]

Same request shape, **1 to 8** ids. One row per session held, in request order,
**at most 7,000 encoded bytes**; eight rows are at most 56,000, plus an envelope
of about 300, under 60,000. A row holds `session`, `status`, `view`,
`covers_to`, `mark`, `mark_to`, cards in drawing order, and for each group how
many cards were left out and how many were open problems. When the cards do not
fit, they leave in this order, oldest first within each class: cards from before
the mark; newer cards; open problems and gaps of any age; "May be waiting on
you" last. With no valid mark every card counts as newer. A card is never
dropped for its own size: it is at most 5,400 bytes and a row's fixed fields at
most 800. "Show all" reads that session with `sessions.insights`.

### `insights.source` [S3]

`{"session","id","epoch"}` with a fact, claim, answer or brief-line id. A
resident session returns at most 4 cited records (plus the one agent message a
claim accepts) re-rendered by the pure renderer with the masking policy of that
moment (section 10c), each at most 1,600 bytes: `entry`, `seq`, `at`, `by`
(`person agent subagent tool attachment harness`), `name`, `text`, `clipped`.
At most 10,000 bytes. Refusals: `not_found` (not held; id not in the view; the
record is gone), `not_resident` (saved: the app shows the stored quotes),
`bad_request`, `stale_epoch`, `unavailable`.

### `insights.caught_up` [S3]

`{"marks":[{"session","mark_to":{"seq":7312,"brief":12,"at":1790000000000},"view":"3.5.41.n"}, …],"epoch"}`,
1 to 24 distinct sessions. Reply
`{"caught_up":{"stored":[{"session","seq","brief","at","limited":"no"}],
"skipped":[{"session","reason":"stale_view"}]}}`. Reasons: `stale_view` (the
view's `generation`, `lineage` and `nonce` are not the copy's now; its revision
may be older), `no_brief` (no `covers_to`
now), `no_change`, `unknown`, `bad_value` (a value the table would refuse, with
the field named in a `field` member; decoding refuses a negative `seq`, a brief
number below 1 and a generation or lineage out of range as `bad_request` first,
so this is a guard that a well-formed request cannot reach, as
`metadata_too_large` is). A session not held is in neither list. The stored
values are `seq = max(old, min(mark_to.seq, covers_now))` and
`brief = max(old, min(mark_to.brief, brief_now))`; `limited` is `yes` when
lowered. The stored `at` follows the caught-up `at` rule of section 5: the
copy's `covers_at` when the stored `seq` is `covers_seq`, otherwise the old
mark's `at` if its `seq` is kept, otherwise the lesser of `mark_to.at` and the
copy's `covers_at`. The reader sends back
exactly the `mark_to` it was given and nothing else about time. The statement
refuses a lower value in SQL. A value the table would refuse (a negative `seq`,
a brief number below 1) is `bad_request` at decode and, if it reaches the
registry, a skip that names it. One failure never fails the rest. Any reader,
own mark only.

### `insights.mark` [S3]

`{"session","card","mark","view","epoch"}`. Any reader. `view` must carry the
copy's current `generation`, `lineage` and `nonce` (the revision may be older),
else `stale_view`; a `view` that is not of the exact form of section 5 is
`bad_request`. `clear` needs no
existing card (grammar only), so a stale mark can always be removed. Any other
mark needs the card in the current view (`not_found`). At 2,000 marks on a session
the reader's oldest mark (by `marked_at`) is replaced. Reply
`{"marked":{"card","mark"}}`. The owner's marks are the labels of note section 8
and change no card, order or count.

### `insights.switch`, `insights.delete`, `insights.budget` [S2]

Owner only. They write the store, so a saved, opening or stopping session is
`not_resident` ("open the session first"). **Turning off and deleting never need
a route and work with the flag off.**

- `insights.switch` `{"session","switch":"on","recipient":{…as shown…},"epoch"}`
  turns on: it needs an explicit `summarize` route now (else `conflict`
  "no summarize model is routed") and the `recipient` object must equal the
  current one field by field (section 9), else `conflict` ("the route changed; read it
  again"). It commits **E** (or **C**) storing the identity and the custody
  token. `"off"` commits **C**; a request in flight finishes and its part is
  stored, and no later request starts.
- `insights.delete` `{"session","confirm":"delete_insights","epoch"}`: section 4.
  A second call answers the same. Reply `{"insights_delete":{"session","generation"}}`.
- `insights.budget` `{"session","grant":"standard","epoch"}` adds 450,000 and
  150,000 to the two limits; a limit above 20,000,000 is `conflict` ("the budget
  is at its ceiling"). Extraction continues from where it stopped.

Refusals: `bad_request`, `stale_epoch`, `unavailable`, `not_found`, `forbidden`,
`not_resident`, `conflict`, `busy` (the session is being deleted).

### What the apps get elsewhere

Approvals, asks and stuck strands come from `sessions.activity` ([050](050-session-activity.md)),
`sessions.attention` ([120](120-attention-feed.md)) and `attention.read` for running
sessions only, and `sessions.saved_attention` ([122](122-attention-catalogue-summary.md))
gives a saved session's counts. They cannot show: an ask's options for a saved
session; a stuck strand, a failed run or an approval's age for a saved session; the
cause or time of a failed run for any. A saved session with no 122 row, or a running
one whose row is `unknown`, shows "Needs not checked", never "needs nothing".

## 8. Marks [S3 code; the rule is fixed here]

**Names.** A *view* `V` is a copy at one `(generation, lineage, revision)`; `K(V)` is
the set of cards built from it. Every brief has a number `b(V)` (`state.briefs`,
never repeated). A card has a position `pos` (a store sequence; none for a count). A
brief has only lines the model wrote, and each becomes a line card. The brief
stores no row that code added: the cards build a row for every open problem no
line under "Open or untested" cites, at view time, from the facts that are open
now (`assemble`), so an open problem is shown whether or not a line cites it and a
row is never older than the facts. A problem shown only as a row is cited by no
line, so it has no `since`. Only lines count as citing a fact, in `since` and in
the cited set below.

Each cited fact `f` has `since(f)` and a `standing(f)`, and a line's
`since(L)` is the largest `since(f)` over the facts it cites. `c(V)` is `covers.seq`,
undefined with no brief or when its entry is off the lineage. A reader's mark is
`(m, mb)`, a sequence and a brief number, stored with `(generation, lineage)`; it is
*valid* when those equal the copy's. A card is **new** iff the mark is valid and `pos
> m`, or (for a line) `since(L) > mb`. With no valid mark a card is
`unmarked`: not new, not counted. The *at-risk set* of a reply is the cards a press
of `mark_to = (c(V), b(V))` must not pass unless they were delivered: every card
with `m < pos <= c(V)`, and every line with `mb < since(L) <= b(V)` whatever its
position. Such a line can stay new by its position after the press, but the press
records brief `b(V)` as sent, so its facts must have been. With no valid mark,
see the addendum of 2026-12-03 at the end of this section.

**`since`.** When brief `N` is written, the machine reads the stored brief `N-1` (an
absent or unreadable cell counts as citing nothing) and builds a map of every fact
cited by a line of `N`. For each such fact: `since_N(f) = since_{N-1}(f)` if
`f` is cited by **a line of `N-1`** *and* `standing_N(f)` equals `standing_{N-1}(f)`;
otherwise `N`. The standing is the one each stored line already carries
(`Line.states`, `brief.gleam:62-72`, the standing when the line was written:
`Current`, `Closed`, `ClaimedClosed` or `Reopened`, compared in full), so a fact
that changes standing (open to settled, settled to reopened, settled again by a
newer fact) is new once, and a fact whose standing did not change is not new again.
The map is stored in the brief cell as `[fact, since]` pairs, **at most 384** (12
cites a line times 32 lines).

**Why a problem shown only as a row does not carry a `since` (the counterexample).**
(1) Brief `N` has a line citing `f1` and none citing blocker `f41`, which is open:
the cards show it as a row, and the map of `N` has no entry for it. (2) A later
part adds `f70`, which settles `f41`; its position is above `c(V)` and no line
cites it. (3) The reader opens view `N`: `f41` is no longer open, so there is no
row card, and the reader presses at `(c, N)`. (4) Brief `N+1` has a line citing only
`f41`. Had a row counted as citing it, `since(f41)` would carry `N` and the line
would not be new, though `f41`'s text was never sent as a line. Because `N`'s map
has no entry for `f41`, `since(f41)` is `N+1`. This case is also caught when the
standing differs (here `f41` is settled in `N+1` and open before). The case the
standing rule cannot catch is the one where the standing is equal in both
briefs, and only the missing entry makes `f41` new there. `insight_since_test` has
both sequences and fails the second if a row counts. This replaces the earlier
design, where the brief stored a row of code for each open problem and the rule
had to say that those rows did not count.

**Rule.** A reply `R` carries `mark_to = {seq: c(V), brief: b(V), at: t(V)}`, where
`t(V)` is `covers.at` (the time of the record at `c(V)`), iff (1) `c(V)` is
defined, (2) every at-risk card is among the cards delivered by `R` and the earlier
pages of the same read (same `view`), and (3) `R` is the last page. No fourth rule is
needed: the copy is complete, and a view that cannot be built fails whole. If any
record a card cites has no stamp the **whole view**
fails: the reply has status `failed`, no cards and no `mark_to`, and the words "a
record this view cites could not be placed". The copy is complete, so `K(V)` is every
card of the view.

**Press and SQL.** A press sends `mark_to` and `view` of the reply the cards on screen
came from. The registry skips with `stale_view` unless `view`'s `generation`,
`lineage` and `nonce` equal the copy's (the revision is not compared), with `no_brief` if `c_now` is undefined, and otherwise
stores `seq = max(old, min(mark_to.seq, c_now))` and `brief = max(old,
min(mark_to.brief, b_now))`; the SQL refuses to lower either within one `(generation,
lineage)`. The stored `at` is the copy's `covers_at` when the stored `seq` is
`c_now`, the old `at` when the old `seq` is kept, and the lesser of `mark_to.at`
and `covers_at` otherwise (the
rule of section 5). **Two limits, stated plainly:** the daemon cannot know that an app drew
what it sent, and a reader can mark only up to the current `covers` and brief number
of the same generation and lineage, so a forged press at most marks the newest data
as read, for that reader alone. The registry keeps no memory of past views.

**Assumptions.** A1 one machine per session sends every copy write, so the registry
receives them in order and `b_now >= B` for every view a reader holds, which makes
`min(B, b_now) = B`. The machine is not the only sender: the `insights.delete`
cleanup (`insights.erase`) is a second one, and the machine and the cleanup are
two processes, so the registry cannot rely on their send order. The ordering rule
is that the registry runs the cleanup before it replies to `insights.delete`, and
handles a later `insights.switch` on only after that reply; the machine writes
nothing for the old generation after the delete committed (**D** removes the
`state` its **P** expects), and a copy write of the old generation that is still
in the mailbox is refused by the `(generation, lineage)` guard, because the stub
the cleanup wrote has the newer generation. A2 the machine checks the leaf and bumps `lineage` before any
copy write (section 3), and never when the walk is cut short. A3 along one lineage a
descendant's store sequence is higher than its ancestor's. A4 brief numbers come from
`state.briefs`, stored in the same transaction as the brief. A5 a fact takes part only
when all its cited records are on the lineage. A6 open rows, claims, answers and gaps
are new by `pos` alone (a reopened problem takes the newer position). A7 the app draws
every page of a read before its button is enabled and sends the `mark_to` and `view`
of that reply. A8 one registry turn applies each press.

**Invariant.** For one reader at one `(generation, lineage)`, let `Seen` be the facts
cited by the lines the reader was delivered, each with the standing shown. After
any stored mark `(m, mb)`, every fact cited by a line of brief `mb` is in `Seen`
with the standing it has in brief `mb`.

**Proof by induction on the presses at one `(generation, lineage)`.**
*Base (no stored mark).* The reply `R` of view `V`, brief `B`, carried `mark_to`. With no
valid mark the at-risk set is every card, so every line of `B` was delivered. The
press stores `mb = B`.
*Step (stored `(m, mb)`).* The press comes from a reply `R` of brief `B`; the mark in `R`
was `(m_R, b_R)` with `m_R <= m`, `b_R <= mb` (stored values never fall).
- *`B < mb`:* the stored brief stays `mb`; the sequence may rise to `min(c(V), c_now)`,
  and every card with `pos` in `(m, c(V)]` was at risk in `R` (its lower end `m_R <= m`)
  and delivered.
- *`B >= mb`:* take a fact `f` cited by a line of `B`, with `s = since_B(f)`. If
  `s > mb`, every line of `V` citing `f` has `since >= s > mb >= b_R` and `<= B`, so it
  was at risk in `R` and delivered. If `s <= mb`, `f` was cited with one standing by a
  line of every brief from `s` to `B`, including `mb`, so by the invariant it is in
  `Seen` with that standing. Both cases give the invariant for `(m', B)`.

So a line that cites only facts of the marked brief, in the standing they had
there, with every cited record at or below `m`, is not new; any other is.

**Cards that are not lines** (open rows, claims, answers, gaps): no card at or
below `m` can be created later at one counter, because extraction only moves forward on
a lineage and `m <= c(V)`; a reopened problem takes the newer position and is new again;
a rewind raises `lineage`, which is the base case again.

| Case | Result |
|---|---|
| a fact leaves and comes back | not cited by `N-1`: `since = N`, new (the only noise) |
| merged or split lines | a line's `since` is the largest over its cites |
| a fact's standing changes (open to settled, settled to reopened) | `since = N`: the line is new once; unchanged standing is not new again |
| a line failed its checks or was cut by the limit | not in the stored brief; its facts get `N+1` when next cited |
| a press from an older view | the `B < mb` case |
| deletion | `generation` rises, briefs restart at 1, old presses are `stale_view` |
| rewind or return to an older branch | `lineage` rises; no mark applies; the base case |
| the first brief | every fact `since = 1`: the base case |
| the previous brief cell lost | every fact gets `N`: new |

**Not covered, stated:** a reworded line about the same facts in the same standing is not
new; text clipped at 1,600 bytes counts as delivered; "delivered" is received, not read
(A7).

**Marks after a rewind: the counter stays.** Lowering every mark to the branch point is
unsafe: a fork inside a stored part rereads records at or below the fork and can yield a
blocker below the lowered mark, and a settlement that leaves the lineage reopens a
blocker whose position is below any floor. The reply carries **`mark_reset: "rewind"`**
when the reader has a stored mark of this generation whose lineage differs from the
copy's, so the app can say "Not caught up yet: this session was rewound".

### Addendum, 2026-12-03: what holds back a mark with no valid mark

**Status**: accepted by the owner on 2026-12-03. It replaces "With no valid
mark, every card" in the definition of the *at-risk set* above.

**The problem.** A reader with no mark could not make a first mark on a session
whose cards did not fit one row, because every card was at risk, counts and
cards above the covered point included.

**The decision.** For a reader with no valid mark the at-risk set is every dated
card with `pos <= c(V)`, and every line with `since(L) <= b(V)` whatever its
position, which is every line of the brief. A count is never in the set, because
it has no position and is never new. A card that is not a line and has `pos >
c(V)` is not in the set: a press stores at most `c(V)`, so it stays new.

A line above `c(V)` stays in the set although its position also keeps it new.
This is the rule that a reader with a valid mark already has, and the proof
below needs it: the press records brief `b(V)` as sent, so the facts its lines
cite must have been delivered.

**What it costs.** The base case of the proof below now reads "every line of `B`
was delivered, by the line rule". Nothing else changes. A reader with no mark
still gets no `mark_to` when a card at or below `c(V)`, or a line, left the row
for its size.

## 9. Configuration, consent, route and budget [S2]

**Flag.** `[insights] development` is `"off"` (default) or `"on"`, read at
start, decoded to a two-variant type; `docs/configuration.md` documents it with
slice 2 (`make doc-check`). With it off: no cell, no copy row, no request, no
mask is built, and every insight command answers `unavailable` except the two
that remove or stop. The migration still creates the tables. **While the flag
exists every session starts off**; only the owner turns one on.

**What is sent, to whom.** Only to the provider the current `summarize` route
names, only after masking, and only for a session whose switch is on, whose
route is explicit and whose approved recipient and custody token are the current ones. Nothing goes
elsewhere in slices 2 and 3.

**Route, no fallback to `main`.** `auxiliary.target` falls back to `main`
(`auxiliary.gleam:157-170`), so it is not used. The machine calls
`provider_gateway.resolve(gateway, model.Summarize)` (`provider/gateway.gleam:886,
898`), which is `Ok` only when the role's chain has a registered provider, as
`blocksummary.route` does (`blocksummary.gleam:332`). A profile's `summarize`
replaces the `[roles]` chain and a profile with none uses it
(`docs/configuration.md:243`). No route: nothing is sent, status `no_route`.

**One attempt at a time.** The gateway cannot give it through a role: `ForRole`
walks the chain inside `attempt` and `continue_terminal`
(`provider/gateway.gleam:2025-2110`), the caller sees one terminal event with the
combined accounting, and the chain's length is private (898). `ForResolved`
makes exactly one attempt (24, 1974) and leaves retry to the caller
(`retry.gleam:31`). So **the machine pins the first entry** (`ForResolved`,
thinking off, no tools, the output cap below, through the capped summarizer as
`blocksummary.route` does, `blocksummary.gleam:332`). Later entries of the owner's
`summarize` chain are never used for insights. The route is `client/insight_route.resolve(catalogue, profile)`; it and the gateway that sends must be built from one `Catalog` value. A Gemini model id is refused (`ModelIdChangesAddress`) unless it is a plain path segment (ASCII letters, digits, dot, hyphen, underscore, not `.` or `..`), because the Gemini adapter puts it in the request path; other dialects send it in the body and are not restricted.

**Consent goes with the recipient.** The recipient is a structure, built by one
pure function (`client/insight_recipient.of_entry(entry) -> Result(Recipient, String)`, with
`same` and `words`, no I/O) from the catalogue entry the resolved `summarize`
target names (`resolved.provider` is the entry's own name, `catalog.gleam:3460,
3539`). **The entry's name, the model and every secret are not part of it.**

| Field | Value |
|---|---|
| `dialect` | `catalog.dialect_to_string(entry.dialect)`, e.g. `anthropic`, `openai`, `openai-responses`, `gemini`, `codex-subscription` |
| `scheme`, `host`, `port` | from `entry.base_url` (`uri.parse`): scheme and host lowercased (a trailing dot is kept: `host.` is an absolute name and `host` may be extended by a search domain, so they can resolve differently and are two recipients), an IPv6 host kept in brackets and lowercased (not compressed: `[0:0:0:0:0:0:0:1]` and `[::1]` differ, which only asks again), `port` the explicit one or 443 for `https` and 80 for `http`. Empty for a subscription entry |
| `path` | the URL path exactly as the adapter sends it, **case kept**. The catalogue already strips trailing slashes from `base_url`; a repeated slash is kept, because `/a//b` and `/a/b` are different requests and so different recipients (asking again is always the safe error). Included because a proxy or gateway can serve different providers on different paths of one host, so host and port alone could send to a provider the owner did not approve; the cost is one extra press when a path changes (for example `/v1` to `/v1beta`). A `base_url` with userinfo, a query or a fragment is refused as `no_route`. (Not verified that the catalogue already refuses them.) |
| `key_name` | the **name** `entry.api_key_env`, never its value; `None` when empty. A switch from a personal key to a work key on one host therefore asks again |
| `profile` | for a Codex entry, `CodexSubscriptionProvider.profile`, which stands for one account (`codex/credentials.gleam:260`, `account_mismatch`); else `None` |

Examples: `{dialect: "openai", scheme: "https", host: "inference.baseten.co",
port: 443, path: "/v1", key_name: "BASETEN_API_KEY", profile: None}`;
`{dialect: "codex-subscription", scheme: "", host: "", port: 0, path: "",
key_name: None, profile: Some("default")}`. Two entries on one host and path with
one key name are **the same recipient**, whatever their names or models, so
rerouting `summarize` between them does not ask. `http://localhost:4000` and
`http://localhost:11434` differ. **Limits, stated:** on an aggregator that picks the upstream processor by model id
on one host and path, changing the model changes who reads the text without a new
press (the words name the model); the same key name with a value from another
account is the same recipient; and the Codex host is fixed inside Loom, so only the
profile distinguishes recipients there. Redirects cannot move a request: `autoredirect`
is false and `autoretry` is 0 (`provider_ffi.erl:547-550`, as the review read it).

The record is stored in `control.recipient` as a JSON object of these fields and
**compared field by field**, not as a joined string. `words` gives the sentence
the app shows, from fixed text, and it **names the model too**: "OpenAI-compatible API at
https://inference.baseten.co/v1, model glm-5.2, using the key named BASETEN_API_KEY.
On some gateways the model decides which company reads the text" or "your ChatGPT
subscription, profile default, model <the configured summarize model>". Changing only the model does not ask again. The press (`insights.switch on`) stores
the recipient and the **custody token** (the op of the `Imported` custody row,
else `""`). Before every **R** the machine recomputes both and sends only when
both equal the stored ones; otherwise status `consent` and the tab says: "Insights
were approved to send to <old words>. This session's summarize route now goes to
<new words>. Nothing is sent until you approve it." with one button that presses
`insights.switch on` carrying the new recipient. **Whenever a session arrives**
(an import writes a new custody op, `catalogue.gleam:1782` keeps the op only for
a repeat of the same transfer) the token differs, so it asks again, including
for a session that returns to a daemon that approved it before. This is possible
because the token is written by every arrival. A request already sent is not
recalled, and no retry starts after the switch goes off or the recipient changes,
because **R** re-reads `control`.

**The reservation, and when it is an upper bound.**
`R = prompt_bytes + 1,024 + out`: the UTF-8 bytes of the request text, 1,024 for
message framing, and `out`. A token covers at least one byte of input, there are
no images or tools, so the input part is an upper bound. A prose profile on the gateway can add up to 65,536 bytes to a request, so the reservation is not a bound there, and the background machine must use a gateway with no prose profiles or count those bytes. **`out` is the cap the
request sends when the provider enforces one**: Anthropic (`max_tokens`,
`adapter/anthropic.gleam:202-218`), OpenAI-compatible
(`max_completion_tokens`, `openai.gleam:138-159`), Gemini
(`maxOutputTokens`, `gemini.gleam:155-159`) and the Responses API with an API key
(`internal/responses_request.gleam:150-162`) send it; the insights caps are 8,192
(extraction) and 4,096 (brief), first values; the brief cap is 16,384 since the addendum of 2026-12-18. **The cap sent is the smaller of that and the entry's own `max_output_tokens`**, so an entry that allows 4,096 is not sent 8,192 and refused for good; `session_view/insight/spend.reserve` returns one opaque `Reservation` whose `send_limit` is the number to put on the request and whose `tokens` count the same number, and `client/insight_send.send` is the only insights caller of the summarizer and takes that number from the reservation, so the cap sent and the cap reserved come from one value. A server may ignore `max_completion_tokens` (some OpenAI-compatible servers read only `max_tokens`); there the cap is not enforced and the reservation can undercount; not verified for any particular server. **The Responses subscription mode
sends no cap** (`responses_request.gleam:162`, `Subscription -> []`), so for a
Codex target `out` is the catalogue entry's configured `max_output_tokens`
(`catalog.gleam:870`, required and positive). Nothing enforces that number at
the provider. **So for such a target the reservation is an estimate, and a
crash (or an unsettled attempt) can undercount when a real answer was longer
than the configured value. Nowhere else.** Where a cap is sent and enforced, the
budget can only overcount; the note's claim is corrected to say so. The status
and `budget.basis: "estimate"` tell the owner. Once usage is reported it is
charged as reported even when above `R`, and sending stops when the share is
used up. (Not verified: that every provider enforces `max_output_tokens` over
reasoning plus text.)

**Who works the numbers out.** `session_view/insight/spend` does all of it, and
the client only passes what it reads from provider types. `reserve(spent, limits,
share, cap, prompt_bytes, configured_output)` makes the one `Reservation` a request
may be sent under: when the dialect sends a cap, `out` is the smaller of the
share's insights cap and the entry's own `max_output_tokens` (an entry that allows
only 4,096 is not sent 8,192 and then refused for good), that same number is the
cap on the wire (`send_limit`), and `R` uses it; when the dialect sends none,
`out` is the configured maximum and `send_limit` is `None`. The machine stores
`stored(reservation)` (the `Spend` with `R` held) before it sends and sends
`send_limit(reservation)`; it has no other number for either. `settle` takes the
share and `R` from the reservation and refuses a `Spend` that does not hold it.
Out-of-range numbers are refused with a typed reason and never clamped: a prompt
below 0 or over 16,777,216 bytes, a configured maximum below 1, an estimate's
maximum over the ceiling of 20,000,000, and an `R` over the ceiling. A maximum
over the ceiling is fine for a dialect that sends a cap, because only the smaller
number is used. The start limits (`start_limits`) refuse the same maximums, a
maximum below 1 for either dialect and one over the ceiling for an estimate, so
no session starts under limits for a maximum that no reservation could use.
Usage is mapped by the client exactly:
`Complete` for complete evidence, `Unreported` only when there are no counts at
all, and everything else, counts the provider did not mark complete and no provider
evidence, as `Partial` with the counts it has, which is charged the larger of the
counts and `R`.

**The cap is a property of the dialect, not of a model.** `catalog.output_cap(dialect)
-> OutputCap` (`CapSent | CapNotSent`) is a `case` over every `Dialect` variant with
no wildcard, so a new dialect does not compile until it chooses (lint R3 refuses a
catch-all). The machine reads it from the resolved entry's dialect; nothing in this
change names a model. For each dialect (all five go through `retry.classify`, one
`ProviderError` type and one `accounting` report, so failure classes and typed errors
do not differ):

| Dialect (`catalog.Dialect`) | Output cap sent | `Length` stop | Reasoning tokens | Missing usage |
|---|---|---|---|---|
| `Anthropic` | yes, `max_tokens` (`adapter/anthropic.gleam:202-218`) | `max_tokens` (614) | optional subset of output (127, 1212) | counted as zero by the adapter; `observed_usage` is `None` when unreported (`core/accounting.gleam:149`), so the reservation is charged |
| `OpenAiCompatible` | yes, `max_completion_tokens` (`openai.gleam:138-159`) | `length` (422) | optional subset (461, 822) | same |
| `OpenAiResponses` (API key) | yes, `max_output_tokens` (`internal/responses_request.gleam:150-162`) | `max_output_tokens` (`adapter/responses.gleam:2415`) | optional subset | `unknown_usage` (`responses.gleam:372`), so the reservation is charged |
| `Gemini` | yes, `maxOutputTokens` (`gemini.gleam:155-159`) | `MAX_TOKENS` (611) | thinking tokens are billed output (header, line 47), so charged once in `output` | same as Anthropic |
| `CodexSubscription` | **no** (`responses_request.gleam:162`, `Subscription -> []`) | as `OpenAiResponses` (2415) | as `OpenAiResponses` | as `OpenAiResponses` |

Rules that hold for every row, none of which guesses a number: a reasoning figure is a
subset of `output` and is never added again (the charge is `max(total_tokens, input +
output + cache_read + cache_write)`); **a reply with no usage reported is charged the
reservation, and the status says the figure is the reservation**; a `Length` stop is a
gap, whatever the dialect; the prompt is plain text that asks for JSON, with no
provider-specific JSON mode, and the answer is parsed totally, so a model that does
not comply costs one retry and then a gap, never a crash; the recipient fields of
section 9 exist for every dialect (a Codex entry has a profile and no address); the
words the app shows have one fixed phrase for each dialect ("Anthropic API",
"OpenAI-compatible API", "OpenAI Responses API", "Gemini API", "ChatGPT
subscription"). Not verified: that every adapter reads absent usage the way the table
says (read from the adapter headers and the cited lines only).

**Starting values for an estimate target, worked.** Typical request sizes: an
extraction request about 42 KB (about 3,500 tokens of instructions, a part of
at most 13,000 characters, up to 75 facts) and 9,000 tokens used; a brief
request about 48 KB and 13,500 tokens. A request is sent only if `used +
R <= limit`. Let `C` be the configured `max_output_tokens`.

| Target, `C` | `R` extract / brief | Limits | Requests sent before the share is used (extract / brief) |
|---|---|---|---|
| estimate, `C` = 128,000, default limits | 171k / 177k | 450k / 150k | 31 / **0** (R exceeds the whole brief share) |
| estimate, `C` = 128,000, **start = default + 2C** | 171k / 177k | 706k / 406k | 60 / 17 |

A reservation larger than a whole share would send nothing, so **for an
estimate target the starting limits are the default plus 2C** (`C` read when the
owner presses on; stored in `control`). Grants add the same 450,000 and 150,000
as before. The cost: the worst real spend before sending stops is about the limit
plus one request (up to `C` plus the prompt). The owner sees
the limits in the header with "estimate".

**Failures: four outcomes.** The machine classifies the typed error of the attempt
(`retry.classify`, `provider/retry.gleam:76-100`). **A success resets every ladder
and both counts of a week of failures.**

| Outcome | Which | Charge | Retry |
|---|---|---|---|
| A | `accounting.attempts == 0` (`stream.gleam:1357`, a local refusal `1516`), or an `HttpError` with a non-terminal 4xx status (408, 429, a transient type) | **0** | `max(retry_after_ms, 60 s)`, then `max(.., 300 s)`, then every 1,800 s |
| B | an `HttpError` 5xx, any `TransportFailed` (a failed connection is charged too), `StreamDisconnected`, a timeout (no `ProviderError`) | `max(reported, R)` | 60 s, 300 s, then every 6 hours |
| T terminal | `classify == Terminal` (permanent labels, a 4xx other than 408 and 429, overflow, cancellation) | 0 for a status line before any stream; `max(reported, R)` for an error after the request was sent | **every 6 hours, at each session open, and at once when the owner presses "Try again"** (or turns the switch off and on); status `failed` with fixed words by label, for example "the provider refused the key" |
| Settled | any response | complete usage as reported, a complete report of nothing the reservation; anything else the larger of reported and `R` (a `Length` answer is a gap) | per the answer |

**After a week of failures every outcome tries once a day.** A run of failures counts as a week when both are true: at least seven full days have passed since the first failure of the run, and attempts have failed on at least seven separate UTC days. The first means the slower pace never starts early. The second means a machine that was asleep or off for most of the week does not qualify. A success ends the run and clears both counts. A clock set back delays the slower pace and never brings it forward, and no day is counted twice. A session open starts a terminal failure's attempt at most once a minute (the owner's "Try again" goes at once). A scheduled time more than a day plus one hour ahead counts as due (the clock moved back); a smaller step back only delays the attempt. Retry advice is cut to one day and a negative or missing value is ignored.
The machine never stops for good, so an expired login that the owner fixes recovers at the next
attempt without cycling any switch. **"A 4xx bills nothing" is an assumption about
providers**, not something the code proves (an `HttpError` is a status line before
any stream); where a provider bills a rejected request the budget undercounts by
that amount (a stated limit). One request at a time for a session, two for the
daemon.

**Usage evidence.** Usage is *complete* only when the adapter has the cache fields it needs (Anthropic: both cache counts; OpenAI-compatible: `prompt_tokens_details.cached_tokens`; Responses: `input_tokens_details.cached_tokens` (cache-write is not required); Gemini: `cachedContentTokenCount`). A server that omits them gets partial evidence and is charged the larger of reported and `R`, which costs requests: with the enforced caps (`R` 51k, 9,000 settled each, limit 450k) about 8 requests are sent instead of 45. A failed connection (`TransportFailed`) is charged `max(reported, R)` even if no byte was sent, because httpc cannot say it was not.

**Most a permanent fault can spend** (one session, one pending request, billed
failure every attempt; A and a 4xx terminal cost 0; a session open or "Try again"
adds one attempt and is bounded by the owner). Attempts a day: B 5 on day 1, then 4
(every 6 hours), then 1 a day after a week of failures; T 4 (plus opens), then 1. The limit caps
the total, because `R` must fit before a send:

| Target (`R` extract / brief) | Day 1 | Days 2 to 7 | After a week | Limit |
|---|---|---|---|---|
| cap enforced (51k / 53k) | 255k / 150k | 204k / 150k | 51k / 53k | 450k / 150k |
| Codex `C` = 32,000 (75k / 81k) | 375k / 214k | 300k / 214k | 75k / 81k | 514k / 214k |
| Codex `C` = 128,000 (171k / 177k) | 706k / 406k | 684k / 406k | 171k / 177k | 706k / 406k |

(extract / brief, each the lesser of `attempts x R` and the share). The cheap case
is the common one: a bad key or a usage limit is a 4xx status line and costs 0, with
4 to 49 attempts a day.

**One summarizer implementation, with an optional typed error.**
`auxiliary.bound_gateway_summarizer` (`auxiliary.gleam:211`) is changed to return
`Result(Answer, Typed)` with `Typed(failure: Failure, error: Option(stream.ProviderError))`:
`error` is the terminal's `ProviderError`, and `None` for a timeout or a lost drain
proof, which has none (outcome B). The existing `Summarizer.ask` and its constructors
are thin wrappers that drop `error` and return `Failure`, so `blocksummary`,
`glance` and `btw` are unchanged and there is one copy of the timeout and drain
logic. **The typed error never reaches a log whole.** The machine logs only a closed
label: the outcome letter, the HTTP status number, the `api_error_type` when it is
in `error_code`'s fixed vocabulary (else `other`) and `retry_after_ms`; never
`message`, which is provider text that can reflect the request, and never
`string.inspect(error)`. The key is already scrubbed from the error
(`diagnostic.scrub_error`, called from `keyed_attempt`, `gateway.gleam:2318`). A test sets a sentinel in the key,
in the provider's error message and in the prompt, and finds none in any log line.

Each request writes its usage row (`auxiliary.record_request`, phase
`insight_extract` or `insight_brief`) before **P**. Pacing (idle times, one
request at a time per session and two per daemon, brief rules) is the machine's
and not wire.

## 10. Privacy fixes that must land before any session can be turned on [S2]

### 10a. Queued prompts that must not be edited

**Code.** `edit_queued_input` (`client/gateway.gleam:7504-7545`) replaces
`item.prompt` with `[UserText(text, None), ..images]` and sets `typed: prompt`;
`editable_content` (7410) joins every text block with a newline and the board shows
`item.prompt`, which for a skill command is the **expanded** document. `typed` is
the whole submitted message, every block, before expansion (`hold_prompt`,
7087-7125; `steer`, 7822-7830; expansion is `skills.expand_message(state.skills,
message)`, pure text, run in `prompt_message` 7016-7025). An ask answer is built by
`attention_answer.prompt_text` (`core/attention_answer.gleam:131`) and recognised
by its first line (`is_prompt`, 195).

**Rule.** The gateway edits `typed` and expands it again.
- `queued_input` (the read) and `held_return` show `item.typed`, so the person
  edits and recalls what they typed, not a skill document.
- `edit_queued_input` is refused with `queued_input_locked` ("this queued message
  cannot be edited; remove it and send it again") when `typed` has **more than one
  text block** (an ACP attachment travels as a second block) or its first text
  passes `attention_answer.is_prompt`.
- Otherwise the edited text replaces the one text block of `typed` **in place**, so
  image blocks keep their original order and positions (today's edit moves the text
  first, which could expand an image-first message that was not expanded before).
  The result is expanded with `skills.expand_message(state.skills, ...)`, which
  expands only when the first block is text and the person's text asks for a skill
  (`skills.gleam:87-106`): a prompt that was not expanded before stays unexpanded
  unless the person's own text now asks for it, exactly as at submit. `prompt`
  becomes the result and `typed` the edited message. A failed expansion answers
  `bad_request` and leaves the item as it was.
- The read and `pending_inputs` rows add `"locked":"yes"` to a locked item and
  keep `editable` as it is, because the web's Remove requires it
  (`web_view/view/queue_input.gleam`, the `current` check).

**Re-expanding runs nothing new.** `expand_message` only rewrites text from the
skills the session loaded at assembly: it reads no file and runs no command at
edit time. What can differ from the original submission: a person who edits
`/review` into `/deploy` gets that skill's text (as typing it would at submit),
and if the loaded skills changed since the original submit the current text is
used. The person sees only `typed`, not the expansion, so the second is not
visible to them; the daemon's skill list is fixed for a session's life
(`state.skills`), so this needs a session reopened between queue and edit (queued
input is memory-only and does not survive one). I take this as acceptable.

**Clients** (searched `packages/tui`, `web_view`, `session_view`; the desktop app
is another repository: **not verified**; ACP has no queue editing):

| Client | Today | After |
|---|---|---|
| TUI (`queue_editor.gleam`, `interaction.gleam:2975`) | edits and saves the joined text; **has no remove** (`remove_queued_input` is not used in `tui/src`) | a locked item is shown read-only with the sentence above. a locked item is removed with a new `x` key in the queue inspector, which sends `remove_queued_input` (`session_view/protocol.gleam:1658`); the key is built with this fix, by the same change. Until it lands, a locked prompt in the TUI is sent unchanged |
| Web (`queue_input.gleam`) | editor with Save and Remove | the same editor on `typed`; a locked item opens read-only with the sentence; Remove works |
| ACP | none | unchanged |

Existing tests that edit a one-block prompt keep working (`gateway_test.gleam:5803`,
`queue_editor_test`, `queue_input_test`).

**Older records.** An answer edited before this fix is stored as the person's
words and cannot be told apart by origin or by any stored mark. This change does
not guess by shape. **Limit:** such a record may support a claim, and every claim
shows its exact quote and "From your message" beside it (note 4.1), which is the
only guard. The number of such records is unknown; no store was read.

### 10b. Text relayed from a remote orchestrator

**Code.** A spawner with `page = "live"` attaches a feed to a session it started
here. The feed's binding is `principal: context.owner`, `authority:
Participant(Operator)` (`client/top_host.gleam:1292-1298`), and its `check`
returns the owner (1346); the gateway builds a connection's origin from the
principal the check returns (`client/gateway.gleam:2558, 3683`). A prompt typed on
the remote page is stored as `Origin(<owner id>, <owner name>)`. The real author
(`attach.principal`, `attach.name`) goes only into a `Decider` for approvals
(`top_host.gleam:1312-1315`).

Options: **B1**, the insights machine ignores origins in sessions that have a
`catalogue_relayed_sessions` row (`manager.relayed_of`): no stored change, no
attribution lost anywhere, old and new records covered, relayed sessions have no
person claims. Rejected: carrying the real principal in the binding (changes presence,
`PrincipalAuthor` at `gateway.gleam:7335` and every reader of an origin; old records
unchanged); a new `Origin` variant (a frozen type and codec); `TriggerOrigin` (the
worker model would read the text as hostile).

**Chosen: B1, plus the check of decision 7.** A human origin counts as a person
only if its principal is in **this daemon's** `access_principals`
(`storage/access.gleam`; the owner's id is `"owner-" <> random_hex()`,
`client/daemon/root.gleam:1063`, so it is unique to a daemon). Any other human
origin is an unknown author ("harness or unknown"). The machine reads, for the
distinct principals in the lineage's human origins, whether this daemon holds
them (one registry call each, bounded by the distinct count) and passes the set
to the pure code as one value (D8: `record.known(set)` makes a `record.Known`,
which never holds the empty id or an id over 128 bytes, and
`record.lineage(entries, leaf, known)` makes `Human` only for a known principal,
else `Unknown(PlainFrame)`).

**The same value is asked again when the cards are built** (D10). A claim or an
answer is stored with its principal, and a session that moves carries them, so
extraction alone is not enough: `assemble.Stored` takes the same `Known`, and a
claim, an answer or a withheld fact's author whose principal is not in it is left
out of the cards with no failure, at every read. The reader is never matched to
an unknown principal, because an unknown principal's card is not built. Counts,
"May be waiting on you", `open_now`, the fit and the heads are all derived from
the cards, so none shows a person this daemon does not hold. An open problem
whose withheld quote came from such a person is still shown, as a row with a
fixed phrase ("A message from a sender this daemon does not know says") and no
name. A relayed session passes `record.no_one()`.

Fails safe for every way a session arrives: made here (its principals are held);
**moved from another daemon** (the first daemon's owner id is not held here, so
those words are unknown; a hand-chosen member id such as `alice` can collide
with a different `alice` here, which this check cannot detect: stated limit);
relayed (B1); old histories with no origin (already unknown). **Cost:** after a
move, the earlier words of the first daemon's owner get no claims and no "From
your messages" row; they stay visible as harness or unknown text, and their facts
and the brief are unaffected. Approvals and every other feature read the stored
origin and are unchanged. **Not verified:** whether a relayed session can itself
be moved (then B1's row is absent on the receiver, and only the `known` check
applies); the readers of an origin found by search are `attention_hold`
(`client/attention_hold.gleam:140-160`), `project_scan` (289) and
`gateway.gleam:8503`; the list is not verified to be complete.

**What a request says about a person.** A rendered record is labelled `PERSON
<name>` only for a human origin whose principal this daemon holds (the `Known` of
D8); any other human origin is `HARNESS OR UNKNOWN` and has no name. A withheld
fact stored earlier is shown to the extraction request as "A person wrote", with
its quote, and never with the stored name, because after a move the stored name
can be that of someone this daemon does not know. A fact written by a tool, a
sub-agent, an attachment or another source is worded as before. The brief request
carries no author at all. A name can still appear inside the text of a record or
in a fact's words, as a quote or in the model's own words; that text is not
checked, and a name inside it is not removed.

### 10c. Removing the exact values of the secrets Loom holds

**Today.** The only masker is shape-based: `telemetry/field.scrub_text`
(`field.gleam:213`; `credential_run` 32 at 268). The only exact scrub is
`diagnostic.scrub_error` (`provider/internal/diagnostic.gleam:73`), one request's
key inside one error. `mask.Policy` has `hosts` and `home` only. **No registry
of secret values exists.**

**Holders, and which can be given to insights**

| Holder | Where | Held as | Given |
|---|---|---|---|
| `[secrets]` results | `client/secrets.gleam:321` (`resolve`), 424 (`store`); run at `client/serve.gleam:1659-1664` for every session create and open | a `dict` in a closure; commands already ran | **Yes**, by `secret.lookup(store, name)`, which runs no command |
| env values for configured names | `provider/secret.gleam:77,90` (`env`, `lookup`) | read at each lookup, no command | **Yes**, same store |
| names to look up | the `[secrets]` names; each model entry's `api_key_env` (`client/catalog.gleam:246`); each MCP entry's `api_key_env` for stdio (`catalog.gleam:316-320`) and for HTTP `McpBearerAuth` and `McpMacaroonAuth` (`catalog.gleam:336-348`), which `mcp.gleam:479,519-545,841-860` look up; `[jev] api_key_env`; `[tools] env` names | | the union |
| **Not given:** the Codex grant (`client/codex/credentials.gleam:19`; a locked file, refreshed on each use, `codex/profile.gleam:1-12`) and MCP OAuth tokens (a locked file); the owner token, browser key and per-session websocket token (`daemon/root.gleam:977,1077-1110`, `host/login.gleam:71`, `client/server.gleam:105-143`: the daemon root's, not a session's); cap tokens, the distribution cookie and key, claim tokens (digests only, `host/claim.gleam:85,109`) | | a lock, a possible refresh, rotation on disk, or a plaintext reader on every session's path that needs its own review. Remote access, pairing, relays, passkeys and CSRF were **not examined** | **No** |

The machine receives **one closure** built in `client/serve.gleam` next to the
store, `fn() -> List(String)`: the value `secret.lookup` returns for each name
above. It runs **no command**, reads no file and takes no lock, so a `[secrets]`
command is never run only for masking (it already ran at session open). It is
called once for each request when the prompt is built, its result lives in
local variables until then, and it is never stored, logged, put in a cell, usage
row, copy, reply or error, and never passed to `string.inspect`. **Rotation:**
the dict is built at the last open (`serve.gleam:1650-1657`), so the mask matches
what the session's own gateway uses; a rotated value is masked from the next
open on; an old value in an old record is shape-masked only (a rotated secret is
normally dead, and a history of old values would be a second store of secrets).

**The mask.** `mask.Policy` gains `secrets` (D7), applied first, before the shape
rules and the cut, to every record's text and to the facts in a brief request.
For each value `v`:

| Rule | |
|---|---|
| Minimum length | a value under 8 UTF-8 bytes, or one repeated character, is not matched and is only counted (a number, never the value), so a one-character value cannot mask everything |
| Forms | up to 25 for each value: raw (1); JSON-escaped (2: the form Loom's own encoder writes, and the one that writes `/` as `\/`); percent-encoded (4: both hex cases, a space as `%20` or as `+`); base64 (18: standard and URL-safe, **at each of the three byte alignments**, and for each the characters the value alone fixes, the same run to the end of the encoded text unpadded, and padded). Shell escaping, hex, HTML entities and others are **not** matched. Percent-encoding escapes every byte except letters, digits and `-._~`, so a value written with `/`, `+`, `=`, `:` or `@` left bare, as a URL path or query may, is **not** matched in that form. At a base64 edge, the characters that are partly the bytes outside the value are not removed: each edge leaves at most four bits of the value, eight in all, and never the whole of a character |
| Whole values only | only a value that appears whole is matched. A value split across lines, or a password inside a longer secret such as a URL, is not matched (a limit); a non-secret value in `[tools] env` is masked everywhere it appears |
| Whitespace | a value is matched without the whitespace around it, and as it is when that differs. A `[secrets]` command's output loses one trailing newline (`client/secrets.without_trailing_newline`: one `\n` or one `\r\n`), so a value has whitespace around it only when the output ended in two newlines, or has a space or a tab at either end, or is an environment variable's value that does. Both patterns are kept, for three reasons. A space at the start of a value shares a base64 character with the first letter, and the trimmed pattern leaves it (` abcdefghij` is `IGFiY2RlZmdoaWo`, and the trimmed value leaves `IG`; `a_space_before_a_value_is_removed_with_the_untrimmed_pattern_test`). A space at the end, with text after it, does the same (`abcdefghij xyz` is `YWJjZGVmZ2hpaiB4eXo`, and the trimmed value leaves `iB4eXo` where the untrimmed one leaves `B4eXo`; `a_space_after_a_value_is_removed_with_the_untrimmed_pattern_test`). And a value too short without its whitespace has no trimmed pattern. A newline at the end is different: its four high bits are zero, like base64 padding, so the trimmed value's end form (`...pag`) already removes the `g` before it. What the untrimmed pattern adds there is the `o` of `...pago` and the `=` of `...ago=` at the end of a text, which come from the newline and the padding and are not more of the value's own text (`a_newline_has_zero_high_bits_so_the_trimmed_end_form_removes_the_g_too_test`, `a_value_with_a_newline_loses_its_whole_base64_at_the_end_of_a_text_test`). A value of only whitespace is not matched, and is counted as skipped |
| Bounds | at most 128 distinct values; a value of at most **4,096** bytes; **16,384** bytes for all the distinct patterns the values are matched as (a value with whitespace around it is two patterns, and a value and the same value with a newline share the trimmed one, which counts once; a value that is not matched has no pattern and counts nothing; this is the one total, `ValuesTooLong` carries its bytes, and it is checked before any form is written or any automaton is built, after the count and the size of each value, which read one pass of the input; 128 values of 4,096 bytes are refused in 5 to 20 ms and under 1 MiB of heap on Erlang); over a text of at most 96 KiB (`default_bounds`, `mask.gleam:2129`). A count, a value or a total over its bound is a refusal that sends nothing (status `failed`, "too many configured secrets", "a configured secret is too long"), and the refusal carries a number and never a value. The matcher is one automaton whose size is about 40 times the bytes of the patterns, so the total bounds it: measured again with the patterns counted, with random values at the limit on Erlang (128 values of 63 bytes with a space on each side, 128 of 128 bytes, or 4 of 4,096) a build takes 0.20 to 0.26 s and leaves at most 39 MiB of heap in the building process (heap held when it returned, garbage included); earlier measurements, not repeated, were 0.6 to 0.75 s and about 64 MiB on Node; at 32 KiB it was 1.2 s and 111 MiB, and 128 values of 4,096 bytes would have been about 1.8 GB. 128 values of 64 bytes take 0.1 s and 18 MiB |
| Replacement | `[secret]` |

**One function builds the mask.** `mask.sending(hosts, home, values)` returns a
`mask.Sending` or the refusal, and `render.parts`, `coverage.unread_parts` and the
prompts accept only a `Sending`, never the bare `mask.Policy` that `mask.default`
is. A caller that is refused the values has no mask and sends nothing; it has no
weaker mask to fall back on. `mask.skipped(sending)` is how many values were not
matched for being short or one repeated character, so the owner is not told they
are safer than they are; the number of places masked in a request is not counted.

Missed, plainly: values split across lines; values the daemon does not hold (a key the person pasted, a
token an agent fetched inside a tool); forms not listed; values under 8 bytes;
the "No" rows above; rotated old values. Those get slice 1's shape rules and
nothing more. A crash inside the mask would print its arguments in an Erlang
crash report; the mask is total (lint R4, R7) and runs in a weft task, so only a
VM fault could do it (not verified).

## 11. Frozen interfaces

No type frozen in spec Part 1 changes. The control commands are additive
(spec line 337 lists the commands that existed; this change adds to it as 050,
120 and 134 did); `queued_input_locked` and `stale_view` are new codes; the
`locked` member is new on a read. The only possible frozen change is a new
`core/message.Origin` variant (`core/message.gleam:35-78`), option B3 of 10b,
which is **not taken**: it changes the codec and every reader and leaves old
records unchanged, where B1 plus the principal check covers them with no type
change. B3 remains available later for correct names.


## 12. What this change asks of main and of the cards branch

**Slice 1 is in main (#1429).** These are changes to it, in the order of the work:

| # | Change | Why |
|---|---|---|
| D1 | `Spend` becomes `{extract, brief, reserved_extract, reserved_brief}` | recovery must charge the right share |
| D2 | `Brief` gains `number` (from `Progress.briefs`) and `model` (at most 128 bytes) | marks and the tab |
| D3 | `Brief` gains `since`, at most 384 `[fact, since]` pairs, built from the lines of the brief and of the previous brief (every stored line is the model's: the brief stores no row that code added), comparing each fact's standing as `Line.states` stores it (section 8). `brief.stamp` is the one function that builds it | a brief's new or changed facts are new |
| D4 | `Progress` gains `briefs`; ends plus gaps bounded at 256 together in `add_gap` and the codec | the code bounds only ends (`progress.add_end`) |
| D5 | `validate.extract` keeps the first 60 facts and the first 30 claims that pass validation; later items are counted in `over_part_cap` without being read, and an item that fails does not use up the cap. The extraction request tells the model the limit and to write blockers and caveats first | a subscription target's output is bounded only by the model |
| D7 | `mask.Policy` gains `secrets` and `with_secrets` and the exact-value pass (whole values only); `mask.sending(hosts, home, values)` is the one function that builds the mask a request is built under (type `mask.Sending`), which `render`, `coverage` and `prompt` accept in place of `Policy`, and it returns `Error` when the values are refused (10c) | 10c |
| D8 | `record.lineage(entries, leaf, known)` makes `Human` only for a known principal (`record.Known`, built by `record.known`, which never holds the empty id or one over 128 bytes), returns the walked entry ids (including skipped entries) and says whether the walk **reached the root** (false at a missing parent or a loop) | 10b, section 3 |
| D9 | `validate` refuses a fact `text` or `why` over **1,280** bytes, a fact `quote` over **640**, a claim `text`, `quote` or `accepts` quote over **640**, and a brief line over **1,600**, counted as `too_long`; a brief line with a control character that JSON writes as six bytes is refused the same way. A fact keeps at most 12 distinct links; a name is at most 160 bytes, a principal 128, a tool or other author 128 | the limits count graphemes (`validate.gleam:165-178, 504-505`; `brief.gleam:288`), so bytes are unbounded, and the cell sizes of section 1 rest on these |
| D10 | `assemble.Stored` takes `known` (the value `record.lineage` was given); a claim, an answer or a withheld fact's author whose principal is not in it is left out of the cards, with no failure; a withheld fact stores its author's principal | 10b: a session that moved here carries the first daemon's claims |
| D11 | `brief.Line` has no `from`; `open_rows`, `has_code_rows` and the code case of the codec go; a brief stores only the model's lines. `codec.encode_part`, `encode_brief`, `encode_state` and `encode_spend` are the only way to make a cell to write; the cell limits are those of section 1 | a brief of rows could pass its cell and no new one could be saved |
| D12 | `session_view/insight/spend` owns every number of the budget: the reservation and the output cap sent (`reserve` makes an opaque `Reservation` holding both and the `Spend` to store), the start limits, grants, the fit check, `settle` and `recover`; a complete report of zero or less is charged the reservation, and a figure is never negative. The client keeps the error class, the retry schedule, the recipient and the mapping of usage to `Report` | section 9 |

(There is no D6; the card builder is the cards branch's.) D9 against the real limits
(`fact_chars` 320, `claim_chars` 160, `quote_chars` 160, `line_chars` 400, each 4 bytes
a character): the existing tests use ASCII and boundary lengths of 321
(`insight_validate_test.gleam:117-131`), so none reaches a byte cap; a new test covers
a 320-character string of 4-byte characters (1,280 bytes, kept) and one byte more
(refused).

**Cards branch** (`insights/cards`, being changed; this change edits nothing there; the
final names may differ, so these are behaviours):

| # | Behaviour the daemon needs |
|---|---|
| C1 | a mark holds a sequence and a brief number, and "is this card new" is asked two ways: by position alone for open rows, claims, answers and gaps, and by position and `since` for a model line |
| C2 | the input of a line carries the largest `since` among its cited facts and the brief's number; an open problem's row is built from the facts and has none |
| C3 | the reader is one of three states (no mark, mark reset by a rewind, a valid mark); a reset mark ages every card `unmarked` |
| C4 | **`mark_to` is not a field of the built cards.** It is one pure function beside the builder, `mark_to(view, delivered, page)`: it takes the built view, the ids of the cards delivered and whether this is the last page, takes the at-risk cards from `at_risk(view)` (a second pure function, so no caller can pass a wrong list), and answers the pair of covered sequence and brief number, or nothing; the reply's `mark_to` is that pair with `at`, the time of the record at the sequence (the reply's `covers_to.at`), which the daemon adds from the lineage's stamps (section 7) |
| C5 | one pure function builds the cards' input from slice 1's values (the daemon does not assemble it by hand). A record with no stamp fails the **whole** view: no cards and no `mark_to` |
| C6 | the open-now listing takes the delivered cards, not all cards |
| C7 | the heads' count of new cards comes from the same two newness functions applied to the `cards` column, so the two cannot differ |

C5 and C6 are done on the cards branch. `input.Row.place` takes the position rule
of section 6 for every open row, not only a reopened one.

C1 to C4 and C7 are built in `session_view/insight` and no daemon code uses them yet:

- C1: `mark.Mark(seq, brief)`, and `mark.is_new_by_position` and `mark.is_new_line`,
  the only two functions that ask whether a card is new. `card.age` is the one place
  that turns a reader's state and a way of asking into an age.
- C2: `input.Line.since` (from `brief.line_since`, set by `assemble`) and
  `input.Written.number`. A `Row` has no field for either.
- C3: `mark.Place` is `NoMark`, `Rewound` or `Marked(mark)`; the first two age every
  card `unmarked` and give no count.
- C4: `card.at_risk(view)` gives the at-risk cards of a built view in drawing order
  (`card.Built` holds the reader's `place` for it), and `card.mark_to(view,
  delivered, page)` with `card.Page` (`LastPage` or `EarlierPage`) gives
  `Some(#(seq, brief))` or `None`. The caller passes the references of the cards
  delivered and cannot choose the at-risk cards, and the daemon adds `at`. Neither
  is a field of `card.Built`.
- C7: `card.basis_of` gives the way a card is asked (`card.OnlyPosition`, or
  `card.PositionAndSince` for a line), and `card.count_new` counts new cards from
  those values through `card.age`, the function that `card.build` uses. The daemon
  reads the `cards` column back as `card.Basis` values (kind `l` is a line) and calls
  `card.count_new`.

## 12b. Pure recipient function [S2]

`client/insight_recipient` (client package, pure, no I/O): `of_entry(entry) ->
Result(Recipient, String)` (an error for a base URL with userinfo, a query or a
fragment), `same(a, b)` (structural, the model not included), `words(r, model) ->
String` (names the model) and the JSON codec used by `control`. Tests: case,
trailing dot, default port, explicit equal to default, IPv6 brackets and case,
a repeated slash and a trailing dot kept as sent (different recipients), path case kept, a name with a control or bidirectional character refused, `words` quoting every name and writing the address whole (only the model is cut, at 128 characters), the characters that look like a double quote shown as question marks, a path of printable ASCII bytes only without the double quote, backslash, number sign and question mark; two entries with one host, path and
key name are equal; a different port, path, key name, dialect or profile differs;
the entry name never appears; the key's value never appears (a sentinel environment
value is searched for in every output); a Codex entry has a profile and no network
fields; `words` is total and names the model.

## Cost

One migration; up to 1,404 cells a session (typically 1 to 2 MB); a copy row of
typically 80 KB, at most 10 MiB; one registry command for each copy write and for
each press; reads of columns for heads and of one view for cards, decoded by the caller; two Agency read commands for resident facts and sources.
The budget refuses requests up to one reservation early (75k to 177k tokens of a
share). Only the first `summarize` entry is used. The mask is one automaton over
all the forms of all the values, up to 25 forms for each of up to 128 values, so it
is linear in the text whatever the number of forms; building it for each request
costs up to 0.75 s and about 64 MiB at the 16 KiB bound on the values (measured,
section 10c). 10a: queued ask answers and multi-block
prompts cannot be edited. 10b: relayed and moved sessions lose person claims.
10c: seven kinds of secret are shape-masked only. A rewind resets every reader's
marks.

## Verification

Each test names the property and how it fails. "Property" means qcheck with a
fixed seed; `statem` for models.

### Slice 2

1. **Prefix.** `reserved_fact_key("insight/fact/000001")` is true; `put_fact`,
   `put_fact_expecting`, the marking deliveries and the blackboard refuse every
   `insight/` key; `facts` lists none. Fails if one door omits it.
2. **Codecs and caps.** Each cell round-trips; an unknown `v`, a missing field, a
   key/number mismatch and a cell over its cap are refused or never written.
3. **Kill at every write (model-based).** Kill the machine before and after each
   of **E R U P F B S C D**, inside each, and at recovery, over generated
   parts, bad-JSON answers, provider failures, 429s and briefs. After reopening:
   (a) `used` never decreases and is at least the sum of charges plus every
   reservation that never settled; (b) fact numbers are 1 to n with no repeat or
   gap; (c) the ends cover each record of a straight lineage exactly once;
   (d) requests sent are at least parts stored; (e) after a delete and a re-enable
   `state` and `spend` exist before the first **R** and a delete during that
   request makes **P** lose; (f) a machine restarted by its supervisor (its caller
   killed after a lost drain proof) runs recovery before sending. Fails if **P**
   and the settle are separate commits or recovery waits for a session open.
4. **Races.** Run the rows of the section 2 table concurrently with the machine:
   switch off, grant, delete, delete then enable, recipient change, a second
   machine. Each gives its listed result; in particular **P** stores through a
   grant and loses through delete and re-enable, and **S** charges the lost
   request. Fails if **P** expects `control`.
5. **Accounting and outcomes.** With a fake provider that settles, reports partial
   usage, reports none, dies, returns a 429, a 408, a 400 (terminal), a 503, a
   dropped stream and a timeout, refuses locally (`attempts == 0`) and reports more
   than reserved: Settled is charged as reported; outcome A (`attempts == 0`, any
   non-terminal 4xx) is charged 0; B is charged `max(reported, R)`; T with a status
   line is charged 0 and after the request was sent `max(reported, R)`, with
   `failed` and fixed words by label. Fails if a 429 is charged or a
   5xx is free.
6. **Cap and estimate.** Targets whose request carries a cap reserve with the
   insights cap; a Responses subscription target reserves with the entry's
   `max_output_tokens`, reports `basis: estimate`, and gets starting limits
   `default + 2C`; a brief with `C` = 128,000 is sent under those limits and not
   under the defaults. Fails if a subscription target is excluded or uses the
   insights cap.
7. **Failure schedule** (virtual clock). A retries at `max(retry_after, 60 s)`, 300 s,
   then every 1,800 s (49 retries after the first failure in the first 24 hours, 50 attempts counting the one that began the run); B at 60 s, 300 s, then every 6
   hours (5 retries on day 1, then 4 a day); T every 6 hours, at each session open and at once on
   "Try again" or a switch cycle, with status `failed` and its words; after a week
   of failures (seven full days since the first, and seven separate failed UTC days) every
   outcome tries once a day; **a success resets every
   ladder and both counts**; an expired key that the owner fixes recovers at the
   next attempt with no switch cycled. For a permanent billed failure the day's
   charge equals the table of section 9 and never passes the share. A short outage
   (one hour of 429s) leaves insights running with nothing charged. No retry starts
   after the switch goes off or the recipient changes. `blocksummary`, `glance`
   and `btw` tests pass untouched, there is one copy of the timeout and drain logic,
   a timeout has `error: None` and is outcome B, and a sentinel in the key, the
   provider's error message and the prompt appears in no log line.
8. **Cut-short answer.** `stop_reason == Length` is a gap, not retried, charged.
9. **One attempt.** Every insight request is `ForResolved`, thinking off, no
   tools; none uses `ForRole` or `auxiliary.target`. With only `main` routed
   nothing is sent and the status is `no_route`.
10. **Consent.** A press stores the recipient structure and custody; changing the
    model, or routing `summarize` to another entry on the same dialect, host, port,
    path and key name, sends; changing the host, port, path, key name, dialect or
    Codex profile gives `consent` and sends nothing; a session that arrives by an
    import, including one that returns to a daemon that approved it before, gives
    `consent` even with an identical recipient; the recipient function's tests of
    section 12b pass. The in-flight request is not
    recalled and no retry starts after the change or a switch off. `insights.switch
    on` with a stale `recipient` is `conflict`; off and delete need no route.
11. **Nothing sent when the flag, the switch, the route or the consent is off.**
    Four runs, one off each: zero provider requests, zero `insight/` writes except
    `control`, zero copy rows, zero usage rows; with the flag off every command is
    `unavailable` except delete and switch off, which work.
12. **Limits and pages.** At 940 facts or 370 claims nothing is sent
    (`limit`); a part adds at most 60 and 30; no read captures over 1,048,576 bytes
    with every cell at its cap; `api.reserved_facts` is never called.
13. **Coverage and lineage.** Over generated navigations: no record after the newest
    end is treated as read; a non-descendant leaf bumps `lineage` once; extending
    does not; a copy write from an older `(generation, lineage)` is ignored; **a walk
    cut short by a missing parent or a loop extracts nothing, writes no brief and no
    copy, never bumps the counter, shows `failed`, and recovers when the walk is
    whole.**
14. **Delete insights.** One transaction removes every fact, claim, `state` and
    `brief`, keeps `spend`, switches off and adds one to `generation`; with 1,000
    facts and 400 claims it completes; a kill leaves all or nothing; delete with
    the flag off and no route works; marks and the copy are replaced as in section
    4 and a retry finishes the cleanup; new facts start at 1.
15. **Delete session, move.** Cascade for three tables; `finish_move` removes the
    source's copy and marks; a moved session keeps its cells, spend and control,
    rebuilds its copy, has no marks and needs a press.
16. **Copy.** Complete for a session at every limit (worst case under 10 MiB);
    over the limit gives `too_large`, no cards, no `mark_to`, never a partial
    row; a reopened blocker's `pos` is the newer of the two; a line's `since` is
    the brief map's, a fact cited by any line of the previous brief keeps its
    `since` and any other gets the new number, and a missing previous brief gives
    every fact the new number; cited non-open facts have quotes in the copy; the answer is built from the newest matching
    message of the claim list; rows with a lagging copy are rewritten at open; a `cards` column over 96 KiB gives `too_large`, never a failed write; a 10 MiB upsert is timed and checkpointed and the number is recorded in the pull request (over 250 ms lowers the limit, section 6).
17. **Migration.** 24 to 25 creates the tables; the version test passes; a fresh
    and a migrated catalogue match; each check refuses a bad value.
18. **The agent's turn is not delayed** (a bound taken from a measurement, noted
    in the pull request).
19. **10a.** A queued prompt with two text blocks and one that is an ask answer: each `edit_queued_input` is `queued_input_locked` and
    the queue is unchanged; a one-block typed prompt edits as before; a queued
    skill command edits `typed` and is expanded again (a failed expansion is
    `bad_request` and leaves the item); an image-first prompt keeps its image
    first and is not expanded; an image after the text keeps its position; a
    plain prompt edited to start with a skill command expands as at submit; the read and `held_return` show `typed`;
    the read says `locked`; the web's Remove works; the TUI shows a locked item
    read-only and its `x` key removes it.
    **Fails without the fix** (`edit_queued_input` joins blocks today).
20. **10b.** A relayed session's owner-origin messages give no claim; a human
    origin whose principal is not in `access_principals` gives none; the same text
    in an ordinary session does; approvals, attention and the transcript are
    unchanged. **Fails without the fix.**
21. **10c.** For values of 20, 64, 7 and 1 bytes, one with `"` and `\`, one with
    non-ASCII and a repeated character: each long value is masked in every
    listed form, including base64 at three alignments, not split across lines (a split value is
    not matched, and the test says so); the short ones are only counted; the rest of the
    text is unchanged; 129 values, a value of 4,097 bytes and values of more than
    16,384 bytes together refuse, with a number and never a value; a value is matched
    with and without the whitespace around it. A property embeds a value in each form at
    random offsets and checks no literal remains, and a base64 test runs every
    combination of the three alignments, eight endings, two alphabets and values of
    8 to 13 bytes. The renderer test uses 128 values that no shape rule masks and
    shows they survive without the pass. **Fails without the pass.**
22. **10c, no command, no leak.** A `[secrets]` command that counts its runs: once
    at open, never again for ten prompts. A sentinel value and its encodings are
    searched for in every log, cell, usage row, copy, reply and error after a
    normal run, a provider error and a kill. **Fails if any string is built from
    the policy.**
23. **Hostile text.** Records and answers containing `insight/` keys, card ids,
    JSON and instructions stay data: no write outside the machine's, no command,
    and the agent sees none of it.

**Dialect matrix (slice 2; fake transports, no model named).** One table-driven test
runs the budget, the failures and the recipient for each of the five dialects with a
fake transport: (a) the request carries a cap exactly when `catalog.output_cap` says
so, and a sixth fake dialect added to the type fails to compile until it chooses;
(b) `R` uses the cap sent, or the entry's `max_output_tokens` when none is sent, and
`budget.basis` is `enforced` or `estimate` accordingly; (c) a reply with usage, with
partial usage and with none is charged as reported, `max(reported, R)` and `R`; (d) a
reasoning figure is not charged twice; (e) a `Length` stop is a gap; (f) each failure
outcome (429, 408, 400, 401, 503, a dropped stream, a timeout, a local refusal) is
classified and charged the same for every dialect; (g) the recipient of two entries of
one dialect on one host differs only as section 9 says, and `words` is the dialect's
fixed phrase plus the model; (h) no test fixture names a real model.

### Slice 3

24. **`mark_reset`.** After a rewind a reader with a stored mark gets `mark_reset:
    "rewind"` and `unmarked` cards; after a truncated lineage walk (missing parent)
    the counter does not move.
24b. **Heads** are columns only (no `view` read); no row for a session not held; a
    member that holds none gets an empty list identical to the list for unknown
    ids; `new_cards` is null without a valid mark and counts `pos` and `since`
    otherwise; 24 rows fit 14,400 bytes. Without heads the ordering test would need
    8 `insight_cards` reads for 60 sessions.
25. **Not holding.** For every read and command the reply for a session the
    credential does not hold equals the reply for a session that does not exist.
26. **Authority at the moment.** Revoke a membership, and change operator to
    observer, between requests: the next uses the new authority; the three owner
    commands are `forbidden` for both.
27. **Epoch and order of checks** as section 7.
28. **Largest replies.** With every limit at its cap and texts of 1,600 bytes
    in 6-byte escapes: `sessions.insights` pages, 8 `insight_cards` rows (each
    at most 7,000), 24 heads and `insights.source` are each at most 60,000 bytes
    encoded; no page is empty; a card is never dropped for its own size. Fails if
    the daemon sends then checks.
29. **Pages.** A long view returns every card once; a `next` from another view or
    section is `stale_view`.
30. **Marks (property).** Generate parts, briefs (some rewritten with old facts),
    claims, answers, rewinds (to any entry, mid-part, abandoned branches, returns),
    deletions, moves, row budgets, page sizes, and presses from two devices with a
    late brief between a read and a press. Properties: (a) `mark_to` appears only
    when rules 1 to 3 hold; (b) after each press every card of the replying view
    made not new was delivered; (c) a stored value never decreases within a
    `(generation, lineage)`; (d) a press from another is `stale_view` and changes
    nothing; (e) the stored value is the max-min of section 8; (f) after a return to
    an older branch no card is hidden; (g) a model line that cites a fact new in this brief, or a fact whose standing
    changed from the previous brief, is new, and a reworded line that cites only
    facts of the marked brief in the same standing is not; (g2) **the row-only
    counterexample** of section 8 (a blocker shown only as a row, which a later fact
    settles or leaves open in the same standing, a press, then a line citing only
    that blocker) yields a new line, and fails if a row counts as citing; (g3) a standing that does not
    change is not new again over many briefs; (g4) a record with no stamp fails
    the whole view: no cards, no `mark_to`;
    (h) a press never stores more than the current `covers` and brief number of the
    same generation and lineage; (i) `mark_to` is computed by one pure function from
    the built view (whose at-risk cards `at_risk` picks), the delivered ids and the
    last-page flag, and is not a field of the built cards. Fails if the rule drops `since`, `lineage`
    or `generation`, or counts instead of comparing positions.
31. **The copy is complete.** A session with 1,000 open facts and 400 claims has a
    copy that holds all; no test of trimming exists, and `mark_to` is withheld only
    for rule 1 to 3.
32. **Line marks.** Replace, clear (without a card), the 2,001st mark replaces the
    oldest, a bad id is `bad_request`, an absent card is `not_found`, a stale `view`
    is `stale_view`, `my_mark` is returned, no other principal sees a mark.
33. **Sources and allowance.** At most 4 records plus the accepted message, masked
    with the exact pass; a saved session is `not_resident`; the 13th read in 4
    seconds is `unavailable`; commands are not counted.
34. **Parity.** `web_view` and the desktop decode the same recorded replies (one per
    status and group, one with an unknown value in each enum) to the same values.
35. **A drive** of several sessions (saved, switched off, a member holding some)
    at 1440 and 390 points in light and dark: the same cards, quotes, counts and
    states in both apps, "Not caught up yet" without a mark, a mark made in one app
    seen in the other and kept after a restart, a card that arrived after the page
    was drawn still new, hostile text drawn as text.

## Decisions accepted by the owner, 2026-12-01

The owner answered "Accept all" to these eight, put in these words. Each is its own
paragraph, so a change to one changes one place.

1. **Any summarize model.** Any model the `summarize` route can name, in any dialect
   Loom supports, is allowed; ChatGPT subscription models such as Luna are only
   today's example. A target whose dialect cannot be sent an enforced output cap
   (today the codex subscription dialect) has a budget that is only an estimate, a
   crash during a reply can undercount, and it starts with a bigger budget (section
   9). The rule follows the dialect and never names a model.

2. **Approval.** Nothing is sent until Insights are turned on for that session and the
   provider is approved. For now, every session starts off. It asks again when the
   service, address, API key setting or codex profile changes, and whenever the
   session moves to another machine or comes back. Changing only the model does not
   ask again, even where the model decides which company reads the text. The app shows
   the model and warns about this (section 9).

3. **Failures.** Insights keep trying after errors, less often over time. When
   retrying is unlikely to help, they try every 6 hours or on "Try again". After a
   week of failures, they try once a day. The app always shows what is wrong. Server
   errors and dropped connections count toward the budget. Most rejected requests do
   not (section 9).

4. **Relayed and moved sessions.** Relayed sessions never show "From your messages".
   In moved sessions, a message shows only when this daemon knows the sender's id. If
   two machines use the same custom id for different people, the wrong person could
   still get credit (section 10b).

5. **Queued edits.** Answers to asks and messages with more than one text part cannot
   be edited while queued. Skill commands can. The TUI cannot remove a queued message
   yet, so locked ones there are sent as they are until the key that removes them
   lands (section 10a).

6. **Marks.** After going back in a session, it says "Not caught up yet" and needs to
   be marked again. A summary line is new if it is based on newer records, if it uses
   a fact that the marked summary did not have or one that dropped out and came back
   later, or if the status of one of its facts changed. Rewording a fact that was
   already sent does not make it new (section 8).

7. **After switching off.** A few cards can still appear just after Insights are
   turned off, when a request had already been sent. No new request is sent, and the
   app says this can happen (section 2).

8. **Saved size.** Loom saves every card in each session, up to 10 MB. If one is ever
   too big, Loom says so and shows no cards, never only some of them (section 6).

Where this text does more than these sentences say: a session open also makes one
attempt after an error that is unlikely to heal (decision 3); the address in decision 2
includes the port and the path; a relayed session that later moves keeps no relayed
row, and then only the known-sender rule applies (decision 4).

## Not yet accepted by the owner

These change what the owner sees or what leaves the machine and are not in the
accepted eight:

- "Delete insights" also turns the session off; turning off and deleting work with the
  flag off and with no route.
- Only the first `summarize` entry of the owner's chain is used for insights.
- Seven kinds of secret are only shape-masked (section 10c): the Codex grant, MCP
  OAuth tokens, the owner token, the browser key, the websocket token, cap tokens,
  the distribution cookie and key; only whole values match; a value shorter than 8
  bytes is not matched.
- Limits on the secret values the daemon holds (section 10c): **4,096 bytes for each
  value and 16,384 bytes for all of them**, the second counted over the distinct
  patterns the values are matched as. A `[secrets]` command's output loses one
  trailing newline, so those values do not normally count twice: a value counts
  twice only when it still has whitespace around it after that (two newlines, a
  space or a tab at either end), and a value and the same value with a newline
  share a pattern that counts once. Past either limit, or past 128
  distinct values, insights **send nothing for every session that uses that
  configuration until the configuration changes**: the status is `failed` and says
  why, with a number and never a value. The values come from the daemon's
  configuration and not from a session, so the refusal is the same for every session.
  Ordinary configurations that can pass them: a large PGP private key (a block with
  several subkeys can be several kilobytes; not measured here), a kubeconfig whose
  certificates and keys are held inline, and several PEM private keys. Measured with
  OpenSSL here: an RSA-2048 key in PKCS#8 PEM is 1,704 bytes, an RSA-4096 key 3,272
  and an Ed25519 key 119. A command that prints a key and its one newline gives a
  value of 3,271 bytes with no whitespace around it, one pattern: three RSA-4096 keys
  are 3 x 3,271 = 9,813 bytes and are accepted, five are 16,355 and are accepted, six
  are 19,626 and are refused (`ValuesTooLong(19_626)`). Ten RSA-2048 keys are
  10 x 1,703 = 17,030 and are refused, and nine are 15,327 and are not. A command that
  prints a blank line after the key gives a value that ends in a newline, two
  patterns of 3,271 and 3,272 bytes, 6,543 for each key: three keys are 19,629 and are
  refused, two are 13,086 and are not. One RSA-4096 key is within the 4,096 of a
  value. A value in `[tools] env` is looked up by name through the same store, from
  the daemon's environment or a `[secrets]` command, and is used as it is, so it has
  whitespace around it only if the variable does; it counts like a secret even when
  it is not one (a path, a name, a flag), because its name is in the list of names
  to look up (section 10c), so a long ordinary setting there can cause the refusal.
- The output cap sent in a request is the smaller of the two caps: the insights cap
  (8,192 for extraction and 4,096 for the brief) and the output maximum of the
  `summarize` entry. Where the dialect sends no cap, the budget reserves the entry's
  maximum as an estimate (decision 1).
- The words for a sender this daemon does not know: a card that quotes such a person
  says "A message from a sender this daemon does not know says", and a request that
  carries a withheld fact of any person says "A person wrote", never a stored name
  (section 10b).
- A session whose history is incomplete (a missing parent) shows `failed` and sends
  nothing until it is whole (section 3); a view that cites a record with no stamp
  shows no cards (section 8).
- Output caps (8,192 and 4,096), at most 60 facts and 30 claims a part, 12 reads in 4
  seconds, 2,000 marks, a budget ceiling of 20,000,000, and the `[insights]
  development` key in `loom.toml`.
- Reading an old session's older facts needs the session to be running.

## Not verified

- Writer time for a delete of about 1,400 cells, the time of a 10 MiB copy write and
  its WAL checkpoint, and the time of the mask, heads, facts and source reads.
- That a provider never bills a rejected 4xx request (an assumption), and that every
  provider enforces `max_output_tokens` over reasoning plus text.
- That `state.skills` cannot change between queueing and editing a prompt; the desktop
  app's queue editing; whether a relayed session can itself be moved; that the list of
  origin readers is complete.
- That the catalogue already refuses a model `base_url` with userinfo, a query or a
  fragment.
- Remote access, pairing, relays, passkeys, CSRF and executor secrets (10c).
- That a stream failure after the request started has `attempts == 1`
  (`stream.gleam:1410-1450`).
- The final names in the cards branch, which is being changed; the count of
  already-edited answers; open pull requests and unpushed branches for a second 135 or
  version 25.

## Addendum, 2026-12-01: the shapes the Insights pages decode

**Status**: PROPOSED 2026-12-01. It takes effect when this pull request
merges. The owner accepted autonomous protocol changes for this work.
**Affects**: the replies of `sessions.insights` and `sessions.insight_cards`
(section 7): the `by` member of a card, the `left` member of a row and the
list name `rows`, the `clipped` member of a card, and the table of kinds. All
four are additive to what the sections above show. No catalogue table, cell or
version changes, and no frozen type of spec Part 1 changes.
**Builds on**: section 7 of this document. Its `cards` example shows `by` and
`clipped` without saying what they hold, and its description of a
`sessions.insight_cards` row says a row holds "for each group how many cards
were left out and how many were open problems" without giving the shape.

### Problem

The web page (merged as #1440) and the desktop page (loom-desktop#27) were
written before the daemon sends any of these shapes. Section 7 names the
members but does not fix what they hold, so each page decoded a draft, and the
drafts are the contract the two pages were built against. With a draft, a
client cannot tell damage from a value it should accept, and the daemon has no
text to build to when slice 3 writes it.

One kind is in a worse position. `session_view/insight/card.gleam` defines
`Settled` and gives it a word (`kind_words(Settled)` is "Settled"), but
section 7's table of kinds does not list it. Both pages therefore draw a
settled line as "Note", which the table reserves for a kind the client does
not know.

### What was considered

For `by`, one alternative was a bare role word on the card, with a person's
name found in a separate list. It was rejected because a card is drawn from
one page of one reply, and a group of people needs the name, the principal and
the number that tells two people of one name apart, none of which the page can
get from anywhere else. A second alternative was to use the name as the
identity of a person's group. It was rejected because two people can have one
name, and a name must never decide whether a person is the reader.

For `left`, the alternative was one count for the whole row. It was rejected
because the page says how many cards were left out under the group that lost
them, and in `people` a group is a person, so the count has to be per person.

For `clipped`, the alternatives were one flag on the card, or one flag for each
text. One flag does not say which text was cut, and a flag for each text adds
eight members that are almost always false. A list of field names costs one
member, is empty in the common case, and can name a new text without a change
to the reply.

For `settled`, the alternatives were to leave it unknown, so that the page
draws "Note" and the line cannot be told from a line of a later kind, or to
send it as one of the existing 19 kinds. The kind says that every fact the
line cites has closed, which none of the 19 says, so the second would have
sent a wrong word. A 20th kind is chosen, because the shared code already
decides which lines are settled and the word "Settled" already exists.

### Decision

**1. `by` on a card.** A card's `by` says who wrote the quote under it. It is
`null` or an object:

```json
{"from":"reader","role":"person","principal":"p-reader","name":"You","same":null}
```

| Member | Value |
|---|---|
| `from` | `reader` or `other`. Required. An unknown word is `other` |
| `role` | `person`, `agent`, `subagent`, `tool`, `attachment` or `harness`. Required. An unknown word is drawn as "Another source" |
| `principal` | an opaque text that tells people apart, or `null`. An empty text is no principal |
| `name` | the name drawn for a person, or `null`. A name of only spaces is no name |
| `same` | `{"number":N,"of":M}` when two or more people drawn under one name must be told apart ("1 of 2"), else `null` |

A card is damaged when `by` is present, is not `null`, and is not an object
with a text `from` and a text `role`. A `name`, `principal` or `same` that
cannot be read is the same as `null`.

Only `from: "reader"` is ever drawn as "you" or as the reader's group. A name
or a role never is, and a person named "You" is drawn as "You (another
person)". The principal is never drawn and is never an element key. A card
whose `by` is `null` has the author "Another source".

A card of group `people`, and an entry of `left` for that group, is put in a
person's group by one rule. `from: "reader"` is the reader's group, "From your
messages", whatever the name or the principal. Otherwise, when there is a
principal, the group is the one for that principal. Otherwise (no principal,
or `by` is `null`) it is the one group for every such person, "From another
person's messages".

**2. `left` on a row, and the name `rows`.** The reply of
`sessions.insight_cards` is `{"rows":[ … ]}`, one row for each session held, in
request order, as section 7 says. Each row has a member `left` that is a list,
empty when nothing was left out. A row without the list is damaged. An entry
is:

```json
{"group":"people","by":{"from":"other","role":"person","principal":"p-7","name":"Ana","same":null},"cards":3,"open":1}
```

| Member | Value |
|---|---|
| `group` | a group of section 7's table. An unknown word is "Other". Required |
| `by` | `null`, or the object of rule 1. It names a person only when `group` is `people`. In every other group it is `null`, and a client ignores it if it is not |
| `cards` | how many cards of that group (and that person) were left out. A whole number of at least 0 |
| `open` | how many of them were open problems. A whole number of at least 0, never above `cards` |

An open problem is what `card.pressing` calls `OpenProblem`: an open row, a
blocker or caveat line, and any card of the waiting group. A gap is not one,
and neither is a settled line (rule 4). An entry is damaged, and the row says
so, when `group` is not a text, when `cards` or `open` is not a whole number of
at least 0, when `open` is above `cards`, or when `by` is present and cannot be
read under rule 1. A client adds up the entries that name one group and one
person. The daemon sends at most one entry for each group that lost cards, and
for each person in `people`.

The page says "3 cards were left out, 1 of them an open problem." (or "2 of
them open problems."), "3 cards were left out." when none was open, "1 card was
left out." for one card, and "1 card was left out, and it is an open problem."
for one open card. A group that has an entry but no card to draw is still
drawn, so that the sentence has a place.

**3. `clipped` on a card.** `clipped` is the list of names of the card's texts
that were cut to 1,600 bytes (section 6): `line_text`, `open_text`,
`open_why`, `quote_text`, `claim_text`, `proposal_text`, `question_text` or
`answer_text`. It is `[]` when nothing was cut. A name that is not in this list
still means a text was cut, and is treated like any name but `quote_text`. A
`clipped` that is missing or is not a list means nothing was cut, and an item
of the list that is not a text is skipped.

For each card the page says, at most once each and in this order, "The quote
was cut short." when `quote_text` is in the list and "The text was cut short."
when any other name is. (The `clipped` of a record that `insights.source`
returns is a different member. It is `no` or another word, and the page says
"This record was cut short." for any word but `no`.)

**4. The kind `settled`.** Section 7's table of kinds lists 19 words. This
addendum adds a 20th, `settled`, which is none of the 19. The complete list is
`status decision result change milestone blocker caveat event progress asked
chose approved limited ruled_out corrected answered gap count waiting settled`.
A card of this kind is a line of the brief's section "Open or untested" whose
cited facts have all closed since the line was written (`card.line_kind`: a
blocker when a cited fact is an open blocker, a caveat when another cited fact
is open, and settled when none is open). The line stays visible. Its group is
`results`, its `source` is `brief`, and its word is "Settled"
(`card.kind_words`). It is not an open problem and counts as none, so it is not
in the `open` of an entry of `left`. It is not in the `open_rows` of a head
either, because that count is of the stored entries of kinds `o` and `w`, and a
settled line is stored as `l`. When its `age` is `before`, it goes in the fold
with the other cards that are not open problems.

The word "Note" remains, and means only a kind that is not one of these 20.
The row of the table in section 7 is read with `settled` added to its values.

### What it costs

The pages decode these shapes today as drafts, so the daemon and the pages
agree only when slice 3 sends exactly this text. Three differences between
today's code and this addendum are not fixed by it, and each needs a code
change of its own. The web page's table of kinds maps `settled` to "Note", and
`insights_damage_test` pins that. The desktop page's `readBy` does not treat an
object without a `from` or a `role` as damage, where the web page does. And the
desktop page keeps an empty `principal`, where the web page treats it as none.

A client written from section 7 alone draws a settled line as "Note", and it
does not read `by` or `left` at all. That is the reason this addendum is
accepted before slice 3 sends the first card. `by` adds a name and a principal
to a card, and the size proof in section 7 does not count them. This addendum
sets no limit on either, so the proof has to be redone when slice 3 sets one.
The 20th kind adds one word to every client's table. A client that does not
have it draws "Note", which is wrong but harmless.

## Addendum, 2026-12-03: the author of an open problem

**Status**: PROPOSED 2026-12-03. It takes effect when this pull request merges.
The owner accepted that the copy records an author for an open problem. The
850-byte bound below was chosen while the change was written, to keep the view
under section 6's limit, and the owner has not accepted it separately.
**Affects**: the `view` text of section 6 (an optional member of each `open`
entry) and the `by` of an open card (rule 1 of the addendum of 2026-12-01).
The member is additive under `"v":1`. No catalogue table or version changes,
and no frozen type of spec Part 1 changes.

### Problem

An open row stores its quote and no author, so a reply can only draw the quote
as "Another source", even when every record the fact cites was written by one
person, tool or agent.

### Decision

- An `open` entry may hold `author`, encoded as `withheld` already is
  (`codec.author_to_json`). The member is left out when there is no author. A
  missing or `null` member means no author. Any other value that is not an
  author is damage.
- A row whose words were withheld names its author in `withheld` and has no
  `author`. A text that gives both is damage.
- An author is recorded only when every record the fact cites has the same one
  (`copy.shared_author`). A person's message that holds the quote only in
  attached material counts as the attachment and not the person. No author is
  recorded when none of the records holds the quote. Names are compared before
  they are cut to their limits.
- A person the daemon does not hold is not named: the row is built with the
  words already used for an unknown sender.
- A member (`,"author":...` as written) of more than **850 bytes** is not
  recorded, and a decoder refuses one. The author is then "Another source". A
  person whose name is at most 160 bytes and whose principal id is the
  catalogue's ASCII identifier of at most 128 bytes needs at most 500 bytes,
  and a tool or other author at most 805, so only a name or principal written
  with longer escapes than the catalogue allows can be over.
- The limit is applied where the author is derived and again where
  `assemble` takes it from the writer (`codec.recordable_author`), so an
  over-long entry costs one row its author and never the whole copy.
- The card of an open row with an author has that author as its `by`, with
  `from` `other`, as a waiting card does.

### The size of the view

The worst-case figure of section 6 (9.16 MB) no longer holds. The figures that
replace it are of the largest views that could be constructed here. **They are
not a proof over every input** the codecs accept.

`insight_open_author_test` encodes two views. Both have every list at its
bound, every row, claim, answer and cited text of 1,600 bytes of plain letters,
the names and principals of claims and answers at their limits and written as
six bytes a byte, sequences of ten digits, and 1,000 open rows that each hold
an author member of 850 bytes.

| View | Bytes | Under the limit of 10,485,760 by |
|---|---|---|
| brief lines and the model name of plain letters, entry ids of 36 bytes | 10,422,995 | 62,765 |
| brief lines written in 2,399 bytes (the longest the brief cell stores), a model name written in 768, claim entry ids of 64 bytes | **10,471,603** | **14,157** |

Section 6 says that each string is clipped to 1,600 **encoded** bytes when it is
written. **No code does that clipping yet.** The codecs limit the bytes of a
string before escaping, and `read.view_of` clips nothing. So the figures do not
cover:

- a row text, why or quote, or a claim, answer or cited text, written in more
  than 1,600 bytes. A fact's text may hold 1,280 bytes that are written in
  7,680, and enough such rows pass the limit with or without authors;
- entry ids longer than those above, or longer numbers.

A view over the limit is refused by `copy.encode_view`, and section 6 has the
writer store a `too_large` row then, never a partial copy. The writer, which
does not exist yet, has to do section 6's clipping.

### Replies

The largest open card with a recorded author (a person whose member is exactly
850 bytes, which is more than a catalogue person's), with three texts of 1,600
bytes, a settlement sentence and four references, is 5,962 bytes, and its row
with the widest fixed fields is 6,301, under 7,000. So it is delivered. A row of
several cards holds fewer when they name authors, because `by` takes bytes of
the same 7,000. A card that leaves is counted in `left`, with its open problems,
as before. Heads carry no author and do not change.

### Known gaps

Neither is changed here.

- An open card's `by` uses the name on the cited record, and two people drawn
  under one name are not numbered apart, as claim cards are by
  `card.same_table`. Waiting cards already behave this way.
- A withheld row's author still comes from the first record that holds the
  quote (`validate`'s rule for `Withheld`), not from an author that every cited
  record shares.

### What it costs

For a catalogue person the member is 52 bytes plus the name and the principal,
about 100 bytes for a typical row, and at most 850 for any row. Sessions of
section 6's typical size (about 30 open rows) grow by a few kilobytes. The
writer has to hand `assemble.Stored` the author of each fact, which it works out
from the rendered records the fact cites.

## Addendum, 2026-12-03: no spending budget

### Problem

Sections 2 and 9 give each session a token budget with two shares, reserve a
bound before every request, charge each attempt and stop sending when a share
is used up. The owner removed that budget before the feature was built: the
`summarize` model it runs on is very cheap and the amount of text is small. In
the owner's words, "budget isn't needed as it's using a very cheap model for
them all and the amount of tokens is negligible".

### What no longer applies

- Commits **R** and **S** and the recovery of a reservation (section 2). The
  machine reserves nothing and settles nothing. **P**, **F** and **B** write no
  `spend`. The rows of the section 2 table that describe a reservation, a charge
  or a settlement describe nothing.
- Section 9's reservation as a stored or spent amount, the start limits, the
  default plus 2C for an estimate target, the share limit, the status `budget`,
  and the figures under "Most a permanent fault can spend". Decision 1's bigger
  starting budget for a target with no enforced cap, and decision 3's sentence
  that server errors and dropped connections count toward the budget.
- `insights.budget` is not served.
- The tests of "Verification" that assert a reservation, a charge, a limit or
  `budget.basis`.

The merged budget fields and codecs stay. `insight/control` writes
`extract_limit` and `brief_limit` as 0 and still requires them on read.
`insight/spend` is created at zero by **E** and never changed. The saved view's
`budget` is all zeros with basis `estimate`.

### What still bounds sending

- The daemon sends nothing unless `[insights] development = "on"`, a
  `summarize` role is routed, the owner turned the session on and the approved
  recipient and custody token are the current ones. The control cell is read
  again just before each request, so a switch off or a new recipient stops the
  next one.
- One request at a time in a session and two in the daemon.
- A request carries at most one part of the session (13,000 characters of
  records) with at most 75 earlier facts, or, for a brief, at most the newest
  300 facts. The 300 is a first value; every open problem still has its own
  card, which code builds from the facts.
- Where the dialect sends an output cap, the request asks for the smaller of
  8,192 (extraction) or 4,096 (brief) and the entry's `max_output_tokens`. The
  `codex-subscription` dialect sends no cap.
- Extraction stops at 940 facts, 370 claims or 256 part ends and gaps.
- Failures back off on the ladders of section 9. An answer that cannot be read
  also goes on the ladder, and so does a commit that fails after a request. The
  second unreadable answer for a part stores its gap and stays on the ladder,
  so a model that never answers readably is not asked about every later part at
  once. An answer cut short by the output limit is a gap, not retried, as
  before; a brief cut short is not asked for again until there is a newer fact.

### The consequence

Nothing caps the total spent. A request that is billed and then fails, or whose
answer cannot be stored, is sent again after the ladder's wait, indefinitely,
and after a week of failures once a day. A success resets the ladder. A machine
or daemon that restarts forgets the ladder and the part that failed once, so it
may send one request sooner than the schedule would have; a crash between a
request and its commit sends the part again.

### Other corrections and additions from building slice 2

- Section 1 says the four marking deliveries refuse `insight/` as `mark.key`.
  They are harness doors that require a reserved mark key, so they do not
  refuse it. No model argument reaches a mark key. `put_fact` and
  `put_fact_expecting` refuse the prefix and `facts` hides it.
- No read of a session's recipient is served yet, so a `conflict` for a changed
  recipient on `insights.switch` also carries `recipient`, the current
  recipient object, and `words`.
- "Try again" is `insights.switch` with `on`.
- A session whose switch has been pressed has a copy that states why nothing is
  sent (`off`, `no_route`, `consent` or `failed`). A session never pressed has
  none. A history that is not whole writes no copy, as section 3 says, so the
  feed keeps showing the last one and only the daemon's log says why.

### From a security review, 2026-12-04

**Consent does not arrive with a session.** Section 9 compares the custody
token stored at the press with the current one, and takes the move's operation
as the token of an arrival. That does not hold. The sending daemon chooses the
operation and sends the whole store, so it could write an approved switch with
our recipient and its own operation; and a session that was imported and whose
onward move was abandoned has the empty token again, which a sender could also
have written. So the receiving daemon now turns the switch off in the received
file before the file is put at the session's path, on a first arrival and on a
repeat that finishes an interrupted one. A control cell that does not read is
removed, and a file that cannot be read or rewritten is not put in place, so
the source asks again. The facts, claims, brief, coverage and the cell's
counters stay. A file with no switch on is left byte for byte as the sender cut
it. An arrived session therefore shows `off`, not `consent`, until the owner
turns it on here. The custody comparison stays as a second check. Section 9's
sentence that the tab asks again "whenever a session arrives" describes a
session that is off. Sessions arrive only by an import: a fork copies no
`insight/` cell, a session an orchestrator's page asked for is created here,
and a file placed in the sessions directory by hand is outside what the daemon
defends against.

**A read asks about at most 256 senders.** A session whose branch, claims,
withheld facts and answered asks name more than 256 distinct principals is not
read: nothing is sent, its copy is `failed`, and the daemon's log says how many
there were. The registry refuses a longer question without reading any of it.

**A session that is off is not read.** Its wake reads the control cell alone:
no branch walk, no question about senders, no mask. The machine sends the last
copy it made, marked `off`, so its cards stay. A machine that has just started
has none, and sends an `off` copy with no cards; the cells are kept, and the
cards return when the owner turns insights on.

**Known gaps, not changed.**

- The failure ladder is held by the machine and forgotten when a session is
  opened again, so each open can send one request whatever the ladder said.
- A whole wake is cut off 60 seconds after the request's own timeout, and that
  margin covers both reads of the session, before the request and after it. A
  session slow to read can lose a wake whose request was already answered,
  which is then a failure on the ladder and is sent again.

### Addendum, 2026-12-11: a press the catalogue could not complete

**Status**: recorded after the build, with no change to the accepted text above.

**The problem.** `insights.caught_up` lists five skip reasons: `stale_view`,
`no_brief`, `no_change`, `unknown` and `bad_value`. A press can also fail
because the catalogue's own write did not complete, for example when a storage
call fails or times out. None of the five says that. The press was valid and
the view was current, so `stale_view`, `no_brief` and `no_change` would be false.
`bad_value` says the reader sent a value the table refuses, and `unknown` says
the daemon does not know the session, and a storage failure is neither.

**The decision.** A press that the catalogue could not complete is in `skipped`
with the reason `unavailable`. It is the word the same daemon gives a read that
the catalogue could not answer, and it carries no `field` member. The session
is held and nothing was stored, so an app treats it as a failure of that press
and may press again; it does not draw "caught up". Every other reason keeps the
meaning given above.

**What it costs.** An app that reads the reasons as a closed set of five has to
accept a sixth. `docs/client-protocol.md` lists all six.

### Addendum, 2026-12-16: a cut-off answer is split, and a gap says why

**Status**: recorded after the build. It replaces the text on a `Length` stop
(the cut-short answer rule of the accepted design) and adds one optional
member. No frozen field changes its meaning, and no wire member is added.

**The problem.** The accepted text made a `Length` stop a gap at once, with no
retry. A part whose answer is cut at the output limit would be cut again if it
were asked again unchanged, but a part of fewer records asks for fewer facts.
So a long part, which is the common case, lost every record in it. The gap card
also said "Could not be read" for every cause, and did not say that the
transcript was untouched. The pill beside "at least N newer records" said
"Not caught up yet", which reads as a fact about the session and not about the
reader's mark.

**The decision.**

- A `Length` stop on a part of more than one record does not make a gap. The
  daemon asks again about the first half of the part's records, and halves
  again while the answer is still cut off. A cap on the records of the parts
  that start inside the cut range is held in the machine's memory, which is not
  durable, so a restart asks about the whole part again. Only a part of a single
  record that is still cut off becomes a gap, and that gap goes on the failure
  schedule, as an unreadable answer does, so a model that cuts off every answer
  is not asked once for each record. Each kept fact is checked against the
  records of the part that was asked about.
- The state cell and the copy view carry an optional `reason` on each gap:
  `cut_off` or `unreadable`. A cell without it, written before this change, has
  no reason, and a value that is not one of the two also reads as no reason. The
  cell version is unchanged: an older reader ignores the extra member.
- The words are composed on the daemon, so the wire `text` of a gap card
  changes and no member is added. The card title is "Not summarized". The text
  is "Records A to B were not summarized", then ": the model's answer was cut
  off.", ": the model's answer could not be read." or ".", then "The transcript
  is unchanged." The web view's pill and the title of a page with no mark say
  "Not marked by you yet". The title for a session that was rewound is unchanged.

**What it costs.** An app that draws the wire `text` shows the new words
unchanged. An app that chooses its own gap title or pill words, as the desktop
app does, keeps the old words until it is changed. A session whose parts are
cut off is asked about more than once, each request billed as usual, about
log2 of the part's records at most.

### Addendum, 2026-12-18: a brief cut off by reasoning

**Status**: recorded after the build. It changes one first value, the brief's
output cap, and the status a session shows after a brief is cut off. No wire
member is added and no frozen field changes its meaning.

**The problem.** A finished session of 1,032 records had its facts read to the
end, and both of its brief requests stopped at the output limit. The usage rows
show why: each reported 4,096 output tokens, all 4,096 of them reasoning. The
summarize model reasoned before answering although the request is sent with
thinking off, which on the OpenAI dialect sends no reasoning setting at all, and
the reasoning used the whole 4,096 cap. A cut brief is not asked for again until
a newer fact arrives, which a finished session never has. The session was left
with no brief, so there was no point a mark could reach, and its status said
`current`, so nothing told the reader why it could not be marked.

**The decision.**

- The brief's output cap is 16,384. A brief of 32 lines of at most 280
  characters needs about 3,000 tokens, and the rest is room for reasoning. The
  cap sent is still the smaller of this and the entry's `max_output_tokens`
  (section 9), and a request is charged what it reports, not the cap.
- A session whose newest brief was cut off, with no newer fact and no records
  waiting, has status `failed` ("Insights could not be updated"), not `current`.
  This holds too when a tail too short to read is waiting, which would
  otherwise say `behind` for good. The rule that a cut brief is not asked again
  until a newer fact arrives is unchanged, and it is held in the machine's
  memory, so a restart asks once more, and so does a press of Try again: one
  request for each press, since a second cut stalls the brief again.

**What it costs.** A brief reserves up to 16,384 tokens of the briefs' share
while it is out, four times the old reservation; the share is charged the
reported usage once it answers. The extraction cap is unchanged: a part cut off
by reasoning is already asked about again with fewer records.
