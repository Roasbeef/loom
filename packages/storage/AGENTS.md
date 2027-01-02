# storage

## Purpose

One session's durable store behind a uniform, backend-agnostic handle:
the `Storage` behaviour of the frozen contract (spec Part 1.2) plus its two
implementations — `memory` (pure maps in an actor) and `sqlite` (one
database file per session, writer lease, private segmented branch index,
migrate-on-open, and the offline precise rewrite). Both pass the same
conformance suite; that suite is the definition of correct. WP-B, extended
by WP-C-full.

The `sqlight` API comes from the `sqlight_loom` Hex package. Its native
dependency, `esqlite_loom`, contains the query-retirement repair and retains
the `esqlite` OTP application name. Hex metadata selects Rebar, so stock Gleam
builds the C library. No upstream `sqlight` or `esqlite` package may coexist
with these forks: they define the same modules.
[ADR-002](../../docs/adr/002-sqlite-binding.md) records the packaging decision.

SQLite register reads share a store-owned `internal/register_cache.Cache`.
Every request still selects and validates its current SQL row; complete persisted
blob equality permits reusing a successful `RegisterValue` decode. Sequences,
absence, ordering and prefixes always come from the current query. The inventory
holds at most 64 blobs and 256 KiB of encoded bytes, clears on overflow and every
close (including failed close), and bypasses larger values. Those limits bound
encoded inventory, not decoded heap bytes. Old values can remain until overflow
or close; there is no transaction, lease or authorization cache.

`storage.get_registers` implements protocol 113's exact-key bulk read. The wrapper
accepts at most 128 raw key occurrences in one namespace, rejects larger requests
with `RegisterReadLimitExceeded(128)` before backend admission, and returns a
dictionary of existing cells with their sequences. Duplicates collapse and missing
keys are omitted. Each call observes one snapshot; SQLite selects current rows
through `internal/register_query` in one indexed statement before decoding them.
Unrequested malformed cells cannot fail the read. Valid empty calls still check
handle closure, and multiple calls do not share a snapshot. No cache policy or
durable format changes.

`domain.source_records` reads one fresh page of at most 100 saved registrations.
`catalogue.domain_source_records` joins the base rows and display layers in one
statement and applies the same complete registration validation as point reads.
The domain itself is decoded and validated once per page; every returned row
still proves its workspace and derived scope identity. `domain.sources` retains
its identity-list contract by projecting this internal read. There is no source
membership cache. `catalogue.is_profile_name` checks at most 32 ASCII bytes;
executor and pool names share that grammar. The original grapheme grammar is an
independent test oracle, including Unicode rejection and length boundaries.

## Key Types

- The catalogue is at `user_version` 26. Each later version has its own embedded
  migration schema (`catalogue_names_schema`, `catalogue_archives_schema`,
  `catalogue_claims_schema`, `catalogue_subtitles_schema`,
  `catalogue_credential_kinds_schema`, `catalogue_logins_schema`,
  `catalogue_recent_folders_schema`, `catalogue_profiles_schema`,
  `catalogue_models_schema`, `catalogue_executors_schema`,
  `catalogue_pools_schema`, `catalogue_moves_schema`,
  `catalogue_deletions_schema`, `catalogue_delegates_schema`, `catalogue_releases_schema`,
  `catalogue_spend_schema`, `catalogue_start_failures_schema`,
  `catalogue_relayed_schema`, `catalogue_projects_schema`, `catalogue_agency_schema`,
  `catalogue_session_attention_schema`, `catalogue_project_details_schema`), and
  `initialize_schema` applies every
  schema an
  older catalogue lacks, then moves the version, in one transaction; a fresh
  catalogue runs the same list after `sql_schema`. A version it does not know
  is refused, so a downgrade needs the pre-upgrade catalogue restored.
- `catalogue.remember_folder`, `recent_folders` and `forget_folder` keep the
  owner's recent folders (protocol-change/074): a table of workspace paths keyed
  by an autoincrement sequence, so recency is an order and not a clock. A
  `Recent` carries that sequence as its `id`, which a page keys its list by and
  a forget names, and which a repeated remember retires. A
  remember deletes, inserts and trims to `recent_folder_limit` (10) in one
  transaction, so a folder appears once, newest first, and the list stays
  bounded. The table belongs to no session and survives every deletion.
- `Registration.profile: Option(String)` is the model profile a session was
  created under (protocol-change/076). Version 9 adds it as a column of
  `catalogue_sessions` (`NOT NULL DEFAULT ''`, the empty string meaning none),
  so it is part of the creation request: `find`, the pages and the
  insert carry it, and a creation retry that names another profile, or none,
  is a `Conflict`. `set_profile` replaces it later (protocol-change/082, a live
  profile switch): one transaction that writes the name and moves the revision,
  a no-op for an unchanged name, and `Invalid` for a name outside the grammar. A
  creation retried after a switch therefore carries the old profile and
  conflicts. It stores the name and never the roles it resolved to.
  `is_profile_name` is the one grammar (lowercase letter first, then lowercase
  letters, digits, `_` and `-`, at most 32 characters) shared with the
  configuration file and the wire. A stored value that is not a name fails the
  read with `Invalid` and is never read as "no profile", because that would open
  a profiled session under the default roles.
- `Registration.model: Option(String)` is the `[models.<key>]` key the session's
  `main` role was pinned to at creation (protocol-change/080), stored as version
  10's `model` column (`NOT NULL DEFAULT ''`, empty meaning none) and carried,
  compared on a retry and read exactly as `profile` is. `is_model_key` is the
  whole grammar: 1 to `model_key_limit` (64) bytes, the column's own bound, since
  a `[models.<key>]` key is any TOML key. Because the column cannot hold more than
  the limit, a stored value is always a key, and there is no damaged-model read to
  refuse.
- `Registration.executor: String` names the `[executors.<name>]` a session's
  workspace is registered on, empty for a local session (protocol-change/078).
  Version 11 adds it as a `NOT NULL DEFAULT ''` column of `catalogue_sessions`,
  so a v10 row reads back as local, and it is part of the creation request: a
  retry that repeats the key with another executor is a `Conflict`. When it is
  set, `workspace` holds the registered workspace name and never a path on this
  host. `validate` enforces the split from the text alone: a local workspace
  starts with `/`, a registered one satisfies `is_workspace_name` (one to 128
  bytes, no `/`, no NUL), and the two cannot overlap. `is_executor_name` shares
  the profile grammar. `set_workspace_default` refuses a registered session with
  `Conflict`, because a default is keyed by the name alone and two executors may
  register the same one. `storage/domain.validate` lets only a `SessionOnly`
  domain carry a workspace name; the workspace aggregate stays path-keyed.
- `Registration.pool: String` names the `[pools.<name>]` a session was created
  in, empty for a session that named none. Version 12 adds it as a
  `NOT NULL DEFAULT ''` column, and it is part of the creation request. A
  pooled session's `executor` is empty at creation and is set once by
  `seed_executor` after its first attach chose one (the executor shown in
  listings), so `reserve` compares the pool and not the executor for a pooled
  registration. A pooled registration's workspace is a registered name, as an
  executor session's is, and `set_workspace_default` refuses it. `is_pool_name`
  shares the profile grammar.
- `catalogue.Custody` says who serves a session, apart from `State` and
  `Visibility`: `Resident` (no row), `Moving(op, to)`, `Moved(op, to)` and
  `Imported(op, from)`. Version 13 adds `catalogue_session_moves(session_id,
  op, peer, state)`, one row per session, with `state` one of `moving`, `moved`
  and `imported`. `custody` reads it; `begin_move`, `finish_move`,
  `abort_move` and `import_session` are compare-and-set transitions, each in
  one immediate transaction, keyed by the move's `op`: source side `Resident ->
  Moving -> Moved` with `Moving -> Resident` for an early abort, target side
  `Resident -> Imported`. Two transitions let a session travel more than once,
  and each needs a new op: `begin_move` on an `Imported` session replaces the
  import row with `Moving` (a session moves onward from the catalogue that
  received it), and `import_session` on a `Moved` session whose tombstone has a
  different op replaces it with `Imported` (a session comes back to the
  catalogue that handed it over, whose registration was kept). Both replace the
  row in one transaction. A repeat of the same op answers the stored custody
  and writes nothing, and the revision moves only when a row changes. Any other
  op, or a transition the stored state does not allow, is `Conflict`. A `Moved`
  row cannot be undone by the op that wrote it, so an abort or an import of
  that move arriving late changes nothing, and `delete` refuses a `Moving` or
  `Moved` session with `Conflict` because the row is the only record of who
  owns it (an `Imported` row leaves with its session). `moving` lists the moves
  still in `Moving`, which a restart resumes. A stored row whose op or peer breaks its
  grammar (`is_move_op`, `is_orchestrator_name`) fails the read with `Invalid`
  and is never read as `Resident`. The table's foreign key to
  `catalogue_sessions` means a registration cannot be removed while its row
  stands.
  `test/storage/catalogue_model_test.gleam` states this machine, with the
  deletion marks and the delegate states, as a pure model (rows by session
  slot: custody, mark, delegate binding, plus a revision counter) and runs
  random command sequences against a real catalogue file with `statem`. It
  compares every answer, then reads back custody, marks, delegate rows, the
  listings and the revision after every step, so a refused or repeated
  transition that wrote anything fails even when its answer was right. Ops come
  from a pool of three, so a stale op is as common as the right one, and the
  generator aims some draws at the states the refusals are about (finish a
  `Moving` session, delete a tombstone). Tags: `custody-answer`, `delete-answer`,
  `mark-answer`, `claim-answer`, `delegate-state-answer`, `registration-answer`
  for answers, and `custody-state`, `mark-state`, `delegate-state`,
  `moving-list`, `deleting-list`, `delegate-count`, `revision` for what is read
  back. A claim for an unregistered session is drawn and answers `Missing`
  (checked before the pair, so it wins over a `Conflict`); a claim is never
  drawn for a session already bound to another pair, whose unique key answers
  a `Database` error the machine does not specify.
  `test/storage/catalogue_parallel_test.gleam` reuses that machine's `step`,
  generator and admission under `statem_parallel`: two branches of commands
  race, each call on a connection of its own to one file, because a single
  `Catalogue` connection cannot be driven from several processes (interleaved
  `BEGIN IMMEDIATE`s fail with "cannot start a transaction within a
  transaction"; the daemon avoids this by having one owner process). It
  generates the contested claims on purpose (one pair from two sessions, one
  spawner's last slot) and its `finish` checks only model-free agreement
  between the listings and the per-session reads, since `finish` is not given
  the model.
- `catalogue.Deletion` (`NotDeleting | Deleting`) marks a remote session whose
  deletion has begun on a session directory member (protocol-change/083).
  Version 14 adds `catalogue_session_deletions(session_id)`, one row per
  session, its foreign key on `catalogue_sessions`. `mark_deleting` checks the
  registration exists and writes the row in one transaction, `unmark_deleting`
  removes it, `deletion` reads it and `deleting` lists every marked session,
  which a restarted daemon finishes. `delete` removes the mark with the
  registration. The client writes the mark in the registry turn that checks no
  slot is open, and admission refuses a marked session; the row is what lets a
  daemon finish a deletion after a crash, because a missing directory record
  alone never deletes anything. The table is defined in
  `sql/catalogue_deletions.sql` and its queries are generated by `make gen-sql`.
  `Visibility` was not given a `Moved` arm: archiving is the owner's choice and
  independent of custody, and a `Visibility` variant would force every
  existing archive match to decide what a moved session means.
- `catalogue.Delegate` is the delegate session a remote orchestrator's subagents
  run in (protocol-change/084). Version 15 adds `catalogue_delegate_sessions
  (spawner, parent_session, session_id, last_contact_ms)`, keyed by the pair
  `(spawner, parent_session)`, with `session_id` unique and a foreign key to
  `catalogue_sessions`. Version 16 adds the `state` column (`open`, `releasing` or
  `released`; `catalogue.DelegateState`), which `set_delegate_state` moves forward
  only: repeating a word is a no-op, going back is `Conflict`, and a word this
  build does not know reads as an `Invalid` row and never as an open session. The
  same version adds `catalogue_remote_releases(parent_session, orchestrator,
  written_ms)` for the spawning side: `write_remote_releases` writes one row per
  orchestrator in one transaction and leaves existing rows alone,
  `remote_releases` lists them and `settle_remote_release` deletes one. Those rows
  name no registration, because the parent session they concern is deleted by the
  time they matter. Both are defined in `sql/catalogue_releases.sql`. A seeded
  child on an executor has a session of its own (protocol-change/107, slice 4b),
  kept in the same table with no change to it: the `parent_session` text is the
  parent's identity for the pair's session and the identity, `/` and the child's
  name for a child's, and `catalogue.Delegate` splits it into `parent_session` and
  `child`. `claim_delegate_child` and `delegate_child_for` take the name (the old
  functions are the empty one), `delegates_of_parent` lists everything one parent
  holds, and a name is a profile-name word of at most 24 bytes so the key fits the
  64-byte column.
  `claim_delegate` is the one write: in one immediate
  transaction it answers the pair's existing row and moves its contact time, or
  records the pair for the given session unless the spawner already holds
  `limit` rows, which answers `AtLimit(held)` and writes nothing, so two callers
  cannot both pass `max_sessions`. A session with no registration is `Missing`,
  checked first; a pair already bound to another session is `Conflict`. `delegate_for` reads by pair and refuses a malformed pair as `Invalid` before anything else, so the registry's first step fails before it creates a session, `delegate_of` reads by session and is
  the marker the manager refuses a move on, `delegates_held` counts a
  spawner's rows, and `delegates` lists every row in session identity order for
  the boot sweep that applies `retain_s`. A stored row that is duplicated or breaks its grammar fails the
  read with `Invalid` and is never read as "not a delegate". `delete` removes the
  row first, which frees the slot. Claims do not move the catalogue revision,
  because no listing shows them.
- `catalogue.Project` and `catalogue.ProjectWorker` are project mode's catalogue rows
  (protocol-change/106, catalogue version 20). `catalogue_projects(project_id,
  workspace, router_session, ledger_path, state, created_ms)` has a unique
  `workspace` (the first version binds exactly one) and a unique `router_session`
  that references `catalogue_sessions`; `catalogue_project_workers(session_id,
  project_id, ticket_id, assignment_seq)` references both and is unique on
  `(project_id, ticket_id, assignment_seq)`. `create_project` and `bind_worker`
  run inside the caller's `atomic` (like `claim_relayed`) and answer any
  constraint refusal, including a missing router or project, as `Conflict`;
  a session that already has a standing is `Conflict` too. `project`,
  `project_of_workspace` and `projects` read, `archive_project` is one
  transaction and idempotent. `project_worker_sessions(project)` is every worker it ever
  had, ended ones too. `project_standing(session)` is the one lookup, in
  one statement, and answers `ProjectStanding`: `NotProject`, `RouterOf(project)`,
  `WorkerOf(project, ticket, seq)` or `MemberOf(project)`; a session found as more
  than one is `Invalid`, never `NotProject`. `ProjectStanding` is separate from the `Standing` types in
  `client/spawners` and `client/session_directory`. The catalogue records the
  ledger path and never opens the file. `delete` does not remove project rows, so
  deleting a router or worker registration is refused by the foreign key.
- `catalogue.ProjectDetails` and `catalogue.ProjectMember` are what the owner says
  about a project and the sessions they put in it (protocol-change/138, version 26,
  `sql/catalogue_project_details.sql`; version 27 adds `routing_note`). `project_details` answers a project with no
  row as named for the last component of its workspace at revision 0, and
  `set_project_details` refuses a revision that is not the stored one as `Conflict`
  and a value outside `project_name_limit`, `project_description_limit`,
  `project_instructions_limit` or `project_routing_note_limit` as `Invalid`. `add_project_member` moves a session out
  of any other project, keeps the first `added_ms` on a repeat, and answers a router
  or a worker with `Conflict` and an unknown or archived project with `Missing`.
  `remove_project_member` is `Missing` unless the session is that project's member.
  All three writes run in the caller's `atomic`. `restore_project` undoes
  `archive_project`. `delete` removes a membership row, so a member can be deleted.
- `storage/project_files` is a project's own SQLite file of shared file versions
  (protocol-change/151; DDL in `sql/project_files.sql`). It records names, digests,
  authors, pins and times and never the contents, which `client/project_store`
  keeps. `save` takes a `place` function and runs it inside the immediate
  transaction, after the limits are checked and before the row is written, so a row never names
  contents that aren't in place. `forget` drops the versions that ended before a
  moment, and `sweep` hands the digests in use to a caller that deletes the rest
  under the same lock; they are two calls because a deletion can't be rolled back
  with the rows (`test/storage/project_files_test.gleam`).
- `storage/project_ledger` is a project's own SQLite file (protocol-change/106,
  "Durable state"; DDL in `sql/project_ledger.sql`, queries in
  `src/storage/sql/project_ledger.sql`, `application_id` "PLDG", `user_version`
  1), one writer, no process of its own. `Ledger` is opaque. `ledger_event(seq,
  at_ms, event_json)` is append-only: events go in and out as JSON text, checked
  with `core/json.parse` and otherwise opaque, because storage does not depend on
  `project`. `append` and `append_with_effects` return the sequence number, the
  latter writing the event and its `EffectDraft`s in one immediate transaction.
  `replay(after_seq, limit)` pages in order (at most `replay_page_limit`, 500);
  `effect_row(kind, key, ...)` holds queued actions: `enqueue` replaces a row with
  the same key and restarts its attempts, `effects_due` lists due rows by time,
  kind and key, `settle` deletes (absent is not an error), `defer` counts an attempt
  and moves the time (`Missing` when the row is gone). `scanner_cursor` is per
  session (`cursor`, `set_cursor`). `compact_before(before_seq, snapshot_json,
  at_ms)` is the retention hook: one transaction that writes the single
  `ledger_snapshot` row and deletes the events below it, requiring the point to
  lie above the earlier snapshot and at or below the newest event (the newest row
  anchors the numbering, since `seq` is not AUTOINCREMENT). A replay that would
  start inside the deleted range is `Compacted(floor)`. A stored row that breaks
  its grammar is `MalformedRow`, never skipped. Times are system milliseconds
  passed by the caller. The tests inject a fault with a trigger on a second
  connection (`test/storage/project_ledger_test.gleam`).
- `catalogue.Relayed` is a top-level session another orchestrator's page started
  here (protocol-change/094, catalogue version 19).
  `catalogue_relayed_sessions(request_id, spawner, session_id, created_at)` has the
  request id as its primary key and a unique `session_id` that references
  `catalogue_sessions`. `claim_relayed` runs inside the caller's immediate
  transaction (`domain.reserve_relayed` is the caller): a request id that has a
  row answers `RelayedFound` and writes nothing; otherwise the spawner's sessions
  that are not archived (a join against the archive table) and its rows created in
  the rolling hour are counted against `RelayedLimits`, a reached cap answers
  `RelayedCapped(cap, limit)` and writes nothing, and a new request reserves the
  registration (key `relayed_key`), binds its session-only domain mapping and
  inserts the row, all or none. A request id that belongs to another spawner is
  `Conflict`. `relayed_for`, `relayed_of`, `relayed_held` and `relayed_since` are
  the reads, `domain.import_relaying` writes, in the import's own transaction, the same row for a session that arrived by a move (`relay_import_in_transaction`: outside the two caps and only when it has none) (protocol-change/108, the addendum on moved sessions), and `relayed_page` lists a spawner's rows newest first in pages of at most
  `relayed_page_limit` (64) with the name and placement, skipping archived sessions so the listing is bounded by the cap, and `delete`
  removes the row before the registration, which frees the place. The table is
  defined in `sql/catalogue_relayed.sql`.
- `access_passkeys(credential_id, principal_id, public_key, sign_count, label, created_at_ms, last_used_ms)` (version 23, `protocol-change/127`, `sql/catalogue_passkeys.sql`) holds the WebAuthn credentials a principal registered. The key is stored as base64url text of a 91-byte P-256 `SubjectPublicKeyInfo`, so no BLOB type crosses the generated queries. `access.add_passkey`, `passkey`, `passkeys`, `passkey_used` and `remove_passkey` are the only writers and readers; a row whose fields fail the check `add_passkey` applied is `Invalid`, never a passkey. A principal holds at most `access.passkey_limit` (8), and `remove_passkey` takes the fingerprint (`passkey_fingerprint`, sixteen hex digits of the SHA-256 of the credential id) and only ever removes the named principal's row.
- `catalogue_session_attention(session_id, pending_approvals, open_asks, open_finds, oldest_open_at, updated_at)` (version 22, `protocol-change/122`, `sql/catalogue_session_attention.sql`) caches one session's attention counts so Home can read a saved session without opening it. `catalogue.record_attention` upserts it, `catalogue.attention` and `attention_for` read it (absence means never read, a zero row means nothing was open), and `catalogue.delete` removes the row before the registration because the schema has no cascade. The row follows custody (protocol-change/122, the addendum of 2026-12-01): `finish_move` and both import paths delete it with the insights (`delete_served_rows_in_transaction`), and `record_attention` reads the custody in the same immediate transaction as the write and does nothing, answering `Ok(Nil)`, for a `Moved` session, while `Resident`, `Moving` and `Imported` still write and `abort_move` keeps the row. `attention` reads a `Moved` session as having no row, which hides rows an older catalogue left; they stay in the file until the session is imported again (a moved session cannot be deleted: `delete` answers `Conflict` for `Moving` and `Moved`; a cleanup would need a new catalogue version). A move row that breaks its grammar fails `attention` for that session, while `attention_for` leaves out only that session and never returns its counts (`stored_attention` returns the row read and the custody read apart; only an `Invalid` from the custody read is excused, and a database error or counts that do not decode still fail the whole call). Per session that is still one statement for the row and one for the move row when a row exists. `test/storage/attention_custody_test.gleam` states this by example, with two connections (a writer looping while another connection finishes the move, and a writer held at the write lock by a raw connection, which is the test that fails if the custody is read before the lock) and against a model of generated histories at three fixed seeds, with a census of what those histories reach; it counts the table's rows directly, because `attention` hides the row of a moved session. The late-report reasoning, with the sender list and what it assumes, is in `protocol-change/122`, the addendum.
- `storage/call_journal` (`sql/call_journal.sql`, protocol-change/164) is a file of its own with its own application id: records of tool calls that wait for one reader. `append` numbers a record, keeps the file under a byte bound by dropping the oldest, and syncs. `confirm` deletes up to a number and never moves the count back, so numbers are never used twice. The journal's random name is stored with the first open. `test/storage/call_journal_test.gleam` holds a seeded model with restarts.
- `catalogue_insight_copies`, `catalogue_insight_caught_up` and `catalogue_insight_marks` (version 25, `protocol-change/135`, `sql/catalogue_insights.sql`, embedded as `catalogue_insights_schema`) hold a session's saved insights copy, each reader's place in it and each reader's marks on cards. `storage/insights` is the typed surface; the machine passes `view` and `cards` already encoded and the module checks sizes, keys and guards and never parses them.
  - `write_copy(catalogue, session_id, Copy) -> CopyOutcome` validates first (`insights.validate` is the one rule for every value with a CHECK or that must fit SQLite's integer: generation and lineage 0 to 2,147,483,647, sequence and `newer_records` at least 0, brief at least 1, a model of 1 to 128 bytes, a card id of 1 to 64 bytes, a time within 64 bits) and then is a guarded upsert in one immediate transaction that also reads custody (one helper, `land`, shared with `erase`). `Written(revision)` (a `TooLarge` status within the limits is stored as the stub and also answers `Written`); `CopyTooLarge(revision, over)` (a `view` over `view_limit` 10 MiB or `cards` over `cards_limit` 96 KiB is stored as the `too_large` stub, so the caller writes nothing more and the old view cannot survive a failed oversize write); `Invalid(field, replacement)` (the bad copy is not stored and nothing is changed or dropped. For a bad value other than the generation or lineage, the same call replaces the row with a valid copy of status `Failed` through the same `land` guard, in one transaction: the same point, no covers, no model, `newer_records` 0, empty cards and view, and the copy's own times or 0 for a time that does not fit 64 bits; `replacement` says whether that copy was `Replaced(revision)`, `ReplacementStale`, `ReplacementMovedAway`, `ReplacementNoSuchSession` or `ReplacementFailed`, for the registry's log. A bad generation or lineage has no point to write at: `NoPoint`, nothing is written. An integer SQLite cannot bind is refused as the field's own name or `Time`, so the binding never raises. The machine does nothing in answer: it gets no reply); `Stale` (the stored `(generation, lineage)` is newer, so a late write cannot replace a newer copy or bring back deleted insights); `NoSuchSession`; `MovedAway` (the session's custody is `Moved`); `StorageError`. Two writes at the same point are both accepted and each adds one to `revision`: one machine sends a session's copies in the order it made them, the command is fire-and-forget so it cannot wait for one to be applied, and the registry applies them in the order it received them. The machine knows what it sent and when, and cannot know whether a copy was written, was older, was refused or failed; the copy it sends next supersedes the last, and the reconcile at open rewrites the copy whatever was lost. Each row has a `nonce` (32 random hex digits, made when the row is inserted, never changed by an update): the view token is `generation.lineage.revision.nonce`, and a row removed (a deleted session, or one moved away and back) and written again gets a new nonce, so a page of one copy can never continue a read of another.
  - `press(catalogue, List(Press)) -> Result(List(PressResult), PressRefused)` runs each press in its own immediate transaction (a batch has at most `batch_limit` 24). A press carries the `nonce` of the view it came from (a `Press.nonce` of 32 lower-case hex digits, else `BadPressValue(Nonce)`); one at another `(generation, lineage)` or nonce than the copy's is `Skipped(StaleView)` (one function, `is_view_of`, judges this for presses and marks; the revision is not compared, so an older view of the same row is accepted); with no copy `Unknown`; with no brief `NoBrief`; with a value the table would refuse `BadPressValue(field)`; otherwise the stored sequence is `max(old, min(request, covers_seq))` and the brief `max(old, min(request, brief_no))`, `old` counting only at the same point, and an unchanged result is `NoChange` (the upsert's `RETURNING seq` comes back empty). `Stored(..., capping: Lowered)` says the copy covers less than the view the reader drew. The SQL guard refuses a lower value, and the copy is read in the same transaction, so a copy write cannot land between the cap and the store. The stored `at` is the time of the record at the stored sequence: the copy's own `covers_at` when the sequence is the copy's `covers_seq` (this wins first, also over an old mark at the same record), the old mark's `at` when the old sequence is kept, and otherwise the lesser of the `Press.at` the reply gave for that sequence (`mark_to.at`) and the copy's `covers_at`, so a forged later time can never label a mark later than the newest covered record. It is never a clock reading. The first rule wins over an old mark only when the row changes: a press that changes nothing writes nothing.
  - `mark(catalogue, session_id:, reader_id:, generation:, lineage:, nonce:, change:, marked_at:) -> MarkResult` sets, replaces (`Put`) or clears (`Clear`) one mark; the view's point and nonce must be the copy's (`MarkStaleView` otherwise), for a clear too, and the caller checks that a card it puts exists in that view. At `marks_limit` 2,000 a new card replaces the reader's oldest mark by `marked_at` then card id (`Marked(evicted: Some(card))`). A bad card id or point is `Refused(BadMarkValue(field))`.
  - `erase(catalogue, session_id, Stub) -> EraseOutcome` is the catalogue half of "Delete insights": the `off` stub of the new generation through the same guard, and only if it is accepted, removal of every reader's caught-up and line marks, in one transaction. `Superseded` removes nothing.
  - Reads take a `session_id` and a `reader_id`, as the attention reads do. This module does not check access: the caller decides whether the reader may see the session, as everywhere else in the catalogue, and must do it before the read, filtering its request to the sessions the reader holds. `heads` (at most 24, columns including `cards`, never `view`), `read_view` (one session's raw view, up to 10 MiB, with the reader's caught-up mark) and `marks` (the reader's own, at most 2,000). Every one is keyed by the primary key; `insights_test` checks each plan with `EXPLAIN QUERY PLAN`. A reader's marks and caught-up rows are never returned for another reader, because the reader id is part of every key.
  - `catalogue.delete`, `catalogue.finish_move` and both import paths call `catalogue.delete_insights_in_transaction` (marks, caught-up, copy, in that order) inside their own transaction; `abort_move` and a repeated import of the same op remove nothing. `test/storage/insights_model_test.gleam` is the model (properties `mark-went-back`, `mark-over-copy`, `mark-outlives`, `write-overwrote`, `rows-left-behind`), `insights_race_test` races three connections, and `insights_migration_test` covers the migration. The model runs five fixed seeds, splits a move into `BeginMove` and `FinishMove` with writes between, and works the caught-up time out from its own copy and presses. It keeps a copy's coverage from falling at one `(generation, lineage)`, because the real machine cannot lower it there (a lineage only extends, so a later brief covers a later record, and a rewind raises the lineage).
- `catalogue_session_worktrees(session_id, base)` (version 24, `protocol-change/133`, `sql/catalogue_worktrees.sql`) holds one row for a session created in its own Git worktree, naming the commit-ish its branch starts from. `domain.reserve_session_with_agency` writes it in the reservation's transaction, `catalogue.worktree_base` and `worktree_bases` read it, `catalogue.is_worktree_base` is the one rule for the text (also used by `client/workspaces.usable_base`), and `catalogue.delete` removes the row. The branch is not stored: it is `loom/<session id>`.
- `catalogue_session_agency(session_id, fan_out, session_strands, depth_mode, depth_cap)` (version 21, `protocol-change/113`, `sql/catalogue_agency.sql`) stores optional per-session `AgencyLimits` overrides without changing `catalogue_sessions`. `domain.reserve_session_with_agency` writes the row atomically on non-default creations, `catalogue.agency_limits` returns `agency_limits.empty` when absent, and `catalogue.delete` deletes any row before deleting the session.
- `catalogue.StartFailure(reason, at)` is why a reservation's start failed
  (protocol-change/093, catalogue version 18). `catalogue_start_failures(session_id,
  reason, failed_at)` holds at most one row per registration, separate from the
  registration so the creation request a retry compares is unchanged.
  `record_start_failure` replaces the row, accepts only a `Reserved` registration
  (`Conflict` for a `Saved` one) and one to `start_failure_limit` (512) bytes of
  printable text, and moves the revision. `start_failure` reads one (a stored row
  outside the grammar fails with `Invalid`, which the registry's listing reads as
  a plain reservation), and `clear_start_failure` deletes one, moving the revision only when a
  row was there. `confirm` clears the row in its own transaction and `delete`
  removes it first, so a row cannot describe a session that started or outlive
  its registration.
- `catalogue.Spend` is what a spawner has used over a rolling day (protocol-change/084,
  catalogue version 17). `catalogue_spawner_spend(spawner, hour_bucket, tokens,
  spawns)` holds one row per spawner and hour, the hour being Unix milliseconds
  divided by `spend_bucket_ms` (`spend_bucket`). `add_spawner_spend` adds to the
  bucket the reading falls in and prunes the spawner's buckets older than
  `spend_day_buckets` (24) in the same immediate transaction, so the table stays
  bounded with no sweep. `spawner_spend` sums the 24 buckets that end at a reading
  in one bounded read, so a day rolls off one hour at a time. The rows name no
  session and outlive every delegate session, which is what lets a day cap bind
  a spawner that opens a fresh session per parent. A name outside the profile-name
  grammar, a negative time and a negative amount are `Invalid` and write nothing.
  The table is defined in `sql/catalogue_spend.sql`.
- `catalogue.Visibility` separates active and archived rows from initialization
  state. Schema version 3 adds `catalogue_session_archives`, migrated atomically
  from versions 1 and 2. `set_visibility` changes the overlay, clears an archived
  workspace default, and advances revision in one transaction. Restore preserves
  the original creation key, name, domain, memberships, and conversation files;
  it does not restore defaults. Owner and member pages exclude archived rows
  before their limit. `archived_page` uses the same revision and bounded shape.
  [Protocol 035](../../protocol-change/035-session-archive.md) defines the boundary.

- `catalogue.seed_subtitle` writes a session's subtitle once
  ([protocol 067](../../protocol-change/067-session-subtitle.md)). Version 5
  adds `catalogue_session_subtitles`, a side table keyed by session ID like the
  name override, so the creation row that `reserve` compares never changes: a
  `Registration` carries `subtitle: Option(String)` from `get` and the pages,
  and `find` and `by_request_key` always leave it `None`. The text is reduced by
  `subtitle_from_prompt` (first nonblank line, whitespace collapsed, controls
  and the zero-width and direction-changing code points removed,
  `subtitle_limit` = 60 characters cut on a word with an ellipsis that counts),
  and the existence check and the insert share one transaction, so the first
  subtitle stands and a later call writes nothing and leaves the revision
  alone. A stored value that breaks the rule reads as `None` rather than
  failing a listing. `delete` removes the row. `catalogue.display_name` is the
  rule for a name about to be written, and `rename` now applies it: blank,
  over 256 bytes, a control, or an invisible code point (`invisible`, which
  `access.new_name` shares) is `Invalid`.
- `catalogue.rename` writes a session display-name override and increments the
  catalogue revision in one immediate transaction. The version-2 migration adds
  `catalogue_session_names`; the embedded `catalogue_names_schema` migrates
  version 1 atomically. Display reads join the override, while `by_request_key`
  and reservation comparisons retain the original creation name. Named queries
  remain SQLC-generated. [Protocol 019](../../protocol-change/019-session-display-names.md)
  defines the owner-facing operation.

- `storage/internal/history_source.{Source, Cut}` binds a read-only native
  connection to its canonical source path. `inspect` reads identity, generation,
  and high-water in one short transaction on that retained connection; `page`,
  `entry`, and `fragment` reuse the snapshot descriptor and byte bounds. Acquire
  never creates a missing conversation or claims its writer lease. The owning
  actor must retain the handle after a failed close; this raw capability is
  linear, not a reusable read-after-close interface.
- `storage/domain.{Domain, Scope}` stores daemon-owned domain configuration and
  memory/index paths separately from session admission. `reserve_session`
  atomically reserves identity and its mapping; `isolate` replaces a private
  mapping with a fresh session-only record without opening or copying files.
  `import_session` takes in a session another orchestrator handed over: for a
  session never seen here it reserves the registration, binds its session-only
  mapping, confirms it and records the `Imported` custody in one transaction,
  so no confirmed registration exists without the row that explains it; for a
  session returning to the catalogue that gave it up it keeps the registration
  and mapping and changes only the row.
  `sources` pages only saved registrations and validates their mapped workspace.
  Existing domain references and repeated isolation retain their original paths.
  The catalogue also reserves `digest_beside(memory_path)` and checks memory,
  index, and digest paths against every destination column in one transaction.
  No file is written at the digest path any more (the distillation pass was
  removed), but it is a function of the memory file's directory, so the check
  is the directory guard: two domains cannot register memory files in one
  directory, which would make them share `loom-memory.notes` and
  `loom-rules.md`. It stays until a migration replaces it.

- `storage/sqlite_policy.{Options, ForeignKeys, Journal}` centralizes connection
  and journal tuning for sessions, the catalogue and search. Record updates
  override a database's busy timeout, foreign-key enforcement, journal mode or
  optional cache target. Connection configuration precedes admission; journal
  configuration follows successful file validation and ownership acquisition.
  `configure_database` runs the journal pragma as a query and compares the mode
  SQLite reports back, so success means the database is in the requested mode
  rather than that the statement ran.
- `storage/access.{Principal, PrincipalKind, Digest, Role, Authority}` holds
  stable daemon identities, current display names, SHA-256 credential digests,
  and per-session operator/observer membership. `bootstrap_owner` creates the
  one owner or verifies its existing active credential; `owner` reads identity
  without changing credentials. `rotate_credential` changes credentials, not
  principal identity. This is an internal DAL, not invitation or gateway policy.
  `invite_member` atomically creates a reserved principal ID, its `Enrollment`,
  and first membership. `rotate_member` voids the open claim, revokes all
  active member credentials and inserts one replacement enrollment;
  `revoke_member` voids the open claim and revokes, retaining the identity and
  grants. These member operations refuse the owner principal.
- `storage/access.{ClaimDigest, Enrollment, Claimed, Membership, ClaimRefusal}`
  hold the claim flow of [protocol 053](../../protocol-change/053-owner-admin-and-claims.md).
  `ClaimDigest` is a separate opaque type from `Digest`, so a claim cannot be
  passed to `authenticate`. `Enrollment` is `ClaimEnrollment(claim,
  expires_at_ms)` (an open claim, no credential) or `DigestEnrollment(digest)`
  (the invitee's own credential, no claim). `claim(store, claim, digest, name,
  now_ms, equal)` binds a digest once in one transaction and answers
  `Claimed(principal, memberships)` (at most 16, in session order) or
  `UnknownClaim`, `ExpiredClaim`, `ConflictingClaim`, `InvalidClaimName` or
  `ClaimStore(error)`. `name` is the invitee's optional display name: trimmed,
  judged by `valid_name` before the first write, and applied in the binding
  transaction only, so a refused name leaves the claim open and a replay never
  renames.
  `claim_known` is the `/v2/claim` upgrade's filter (exists and not void), and
  `fingerprint` is a digest's first 16 hex characters. `claim` takes a `Bearer`
  digest only; `claim_login(store, claim, digest, name, now_ms, expires_at_ms,
  equal)` is the browser claim's (protocol-change/065, PR 9) and takes a
  `Browser` one, writing the login row as `issue_login` does with its instant
  and its end, so a claim bound as a login always has an expiry. Both run the
  same `redeem`, whose replay of a lost reply is recognised only for the kind
  it bound. A claim-bound login is also the principal's credential:
  `principal_active_credential` lists it with the instant the claim was
  redeemed, beside the `logins` count.
- `storage/access.{Signin, SigninPage, Stamp}` and `issue_login`,
  `signins_page`, `revoke_login`, `revoke_logins`, `revoke_all_logins` and
  `resumed` are the browser login's rows (protocol-change/065, PR 8).
  `issue_login` writes one `Browser` row with its minting instant, its token's
  expiry and, for a device link's login, the issuing login's fingerprint
  (`issued_by`). `signins_page` lists a principal's active unexpired logins in
  fingerprint order. `revoke_login` finds a login by principal and fingerprint
  among `browser` rows only; `revoke_logins` signs a principal out everywhere;
  `revoke_all_logins` is a daemon start's answer to a new root key. `resumed`
  writes `last_resumed_ms` at most once in `resume_stamp_window_ms`.
  `Listing` gains `logins`, the count beside `credential`.
- `storage/access.{Listing, CredentialSummary, ListingPage, MembershipPage}`
  are the owner's read side (protocol-change/053 phase 2). `principals_page`
  lists principals in ID order with one credential state each: the active
  credential's fingerprint and, when a claim bound it, `claimed_at_ms`; an open
  claim as its remaining lifetime; an expired unredeemed claim; or nothing.
  `memberships_page` lists one principal's sessions with their current display
  names. Both read one coherent snapshot, fetch `listing_limit + 1` rows and
  report only that another page exists, and return no digest, claim or token.
  The credential-state lookups scan `access_credentials` and `access_claims` by
  principal, since neither has a principal index; a page is at most 100
  principals and the tables hold one row per enrollment.
  `session_members_page` (protocol-change/065, the fifth addendum; `SessionMember`,
  `SessionMemberPage`) is the other direction of `memberships_page`: one session's
  members in principal order with the name and role each holds there, `Missing`
  for a session the catalogue does not hold. Its query scans `access_memberships`
  by session, which the primary key (principal, session) does not index; the
  owner-only call and the table's size make that accepted rather than an index
  and a catalogue version.
- `storage/catalogue.{Catalogue, Registration, State, Page}` holds daemon
  metadata in a separate SQLite file. `Reserved` and `Saved` describe file
  initialization, not runtime liveness. `reserve` is idempotent by creation
  key; `by_request_key` recovers the original registration before a retry
  allocates an id, path, or timestamp. `workspace_default` reads a workspace's
  saved choice; `set_workspace_default` changes it only to a registration in
  that workspace. `member_page` applies membership in SQL before its 100-row
  limit, so a continuation never exposes an unrelated session identity.
  The catalogue revision advances on registration, names, visibility, defaults, or membership changes,
  not on identical retries.
- `storage/snapshot.{Reader, Plan, Cut, Descriptor}` supplies bounded client
  reads without changing the frozen `Storage` record. A declarative plan
  selects register namespaces/prefixes or `ExactKey(namespace, key)` and follows
  bounded references. `OptionalPrefixedField` follows a selected source's
  nullable string field into an exact prefixed key. Missing optional metadata
  is omitted, while other read failures and capture budgets still apply.
  The gateway uses this for the latest child operation's lifecycle fact.
  Missing exact keys are omitted; a caller needing absence
  reports must compare requested keys with returned cells. Exact selection uses
  the existing indexed header lookup, accounts before payload fetch, and never
  scans prefix neighbors. Capture
  copies a coherent high-water, stats and metadata; later descriptor pages and
  raw entry fragments retain no transaction. The existing backend actor owns
  every read. The snapshot collector admits complete header budgets before
  materialization. SQLite joins admitted namespace, key and sequence identities
  in batches of up to 256 while keeping the same deferred transaction and decode
  order. A single header uses the exact point read. This capability creates
  neither a reader process nor a lease.
  Each function takes a final wait budget in milliseconds, capped at 5,000.
  The shared monitored exchange in `internal/snapshot_call` returns
  `ReadTimedOut` or `ReaderUnavailable` instead of panicking. Only the
  second proves the actor dead; the first is a deadline, and a late reply
  lands in the mailbox of the process that made the call, so a long-lived
  caller makes the exchange from a short-lived weft run (the gateway's
  transfer capture does). Measured on a 28 MB, 4,727-message real session,
  `capture` takes 1.5 to 11 ms: the cut reads the maintained `session` row for
  stats and high-water, index ranges for registers, and one `ix_entry_seq`
  search for the recent window, so its cost does not grow with history. A
  timeout therefore means the actor was busy elsewhere, not that capture is slow.
  `KeyPage(namespace, prefix, after, limit)` selects at most 100 ascending
  register headers after an exclusive key cursor, before values are copied.
  Every page is a fresh coherent cut; a removed cursor still names the same
  key boundary, and pagination retains no transaction between calls.
  `Reader.lineage(from, before_seq, limit, wait)` returns one entry's ancestry
  as ascending descriptors: `from` and the entries below it down their parent
  links, below the exclusive high-water `before_seq`, at most `limit` (never
  over `page_limit`, 100) and at most `lineage_bytes_limit` (2 MiB) of payload
  past the first record, which is always returned (protocol-change/072). It
  costs the records it returns and not the distance between them: each step is
  one primary-key probe of `entries` (`SnapshotEntryHead`, one query per step,
  since sqlc cannot generate a self-referencing recursive query), so the writes
  of other strands between a strand's records are never read. `snapshot.lineage`
  owns the walk and its bounds, and each backend supplies only the step
  (`snapshot_sqlite.lineage`, `snapshot_memory.lineage`). Every step asks for an
  entry below the sequence of the one before, so a corrupt parent link ends the
  walk instead of looping, and an entry the store lacks ends it as a root does.
- `storage/sql` contains parrot/sqlc-generated catalogue and snapshot queries.
  `storage/sql_schema` embeds catalogue `sql/schema.sql`; `session_schema`
  embeds conversation `sql/session.sql`; `catalogue_names_schema` embeds the
  version-2 name-override table; `catalogue_archives_schema` embeds the version-3
  archive overlay. Generation loads all four schemas for
  query checking, but each database executes only its own schema. `make gen-sql`
  regenerates these artifacts, and tests pin them to their sources. The
  embedding is `dev/embed_schema.gleam` (`gleam run -m embed_schema` from this
  package): it embeds every `sql/*.sql` file as `<stem>_schema.gleam` (except
  `schema.sql`, which is `sql_schema`), refuses non-ASCII text because parrot
  slices by byte offset, and with `load-order` prints the order a scratch
  database loads the files in. That order is the base schema, the
  `catalogue.migrations` list in version order, `session.sql`, then the rest
  by name; a new `sql/*.sql` file needs no registration with the script.
  `test/storage/embed_schema_test` pins every committed module to its source.
- `storage/catalogue.{query, statement, atomic, coherent}` are internal
  generated-query adapters for access metadata. They reuse the catalogue
  connection and its existing daemon owner; they introduce neither a connection
  nor an actor. `atomic` is the write seam (`BEGIN IMMEDIATE`) and `coherent`
  its read-intent sibling (`BEGIN DEFERRED`); neither may be nested inside the
  other, since SQLite has no nested transactions and the inner rollback would
  discard the outer transaction's writes.
- `storage/storage.Storage(handle)` — a record of functions closed over a
  backend handle: `commit`, `get_entries`, `get_register`,
  `list_registers`, `scan_branch`, `scan_entries`, `scan_entry_heads`,
  `scan_usage`, `stats`, `close`. `scan_entry_heads` is `scan_entries`
  projected to `EntryHead` (id, parent, seq) with no payload read; the
  conformance suite pins it to the full scan
  ([protocol-change/066](../../protocol-change/066-entry-heads-scan.md)).
  `session` erases the handle type to `Storage(Nil)`.
- `storage/storage.{BranchScan, EntryScan, UsageScan}` — the three query
  shapes, built with the pipeline builders (`branch_scan`,
  `branch_stop_at_kind`, `branch_cursor`, `entry_seq_range`, ...).
- `storage/storage.StorageError` — the read-path error type, deliberately
  distinct from `core/tx.CommitError` which the commit path keeps frozen.
- `storage/memory.MemoryState` — the storage model as pure data (entries, a
  children index, registers, the usage ledger, the stats projection, next
  seq). Every mutation is a pure function over it, so the conformance suite
  can drive the model with no process involved.
- `storage/memory.retire_closed` stops a sealed memory actor with a normal
  exit; an unsealed handle is refused, and a handle whose actor is gone
  returns `Ok(Nil)`. The memory `Storage` operations monitor the actor, so a
  call on a retired handle returns `HandleClosed` (`Faulted` for commit)
  instead of exiting the caller.
- `storage/sqlite.{Config, OpenError, Segment}` — file path, lease owner,
  lease TTL, busy timeout; the segmented branch-index window type.
  `OpenError.UnsupportedVersion(found, supported)` is the fail-closed
  answer to a file this build cannot read.
  `AdmissionBusy` preserves SQLite's native busy code only for a refused
  `BEGIN IMMEDIATE` before ownership. It permits bounded admission waiting
  without guessing error text. Busy failures after lease claim, migration,
  commit or close retain their original failure and custody meaning.
- `storage/sqlite.transfer_startup(handle)` unlinks the original SQLite actor
  only after cleanup publication is acknowledged, and returns that actor's PID.
  A failed builder cannot discard the published actor's lease-release proof.
- `storage/sqlite.Migration(from_version, statements)` — one migrate-on-open
  step, run by `open_with_migrations`; the chain itself is owned by
  `session.migration_chain`. `sqlite.storage_version` is 1, so the chain is
  empty today.
- `storage/sqlite.{record_identity, identity}` — the catalog row's
  identity projection (`protocol-change/008`): `record_identity` writes
  the session's canonical id into the metadata blob and its parent's into
  the long-reserved `parent_session_id` column, and `identity(path:)`
  reads both back without taking the writer lease, the way
  `generation(path:)` does. Both are a **projection** — the session's
  `session/id` / `session/parent` register cells are the truth — so it
  needs no schema version bump and a failed write costs only a repair on
  the next open.
- `storage/sqlite.read_entry` — a path-based, read-only lookup for exact
  history recall. It checks canonical session identity and uses the total
  entry decoder without acquiring a writer lease. Missing files are not
  created; source paths must come from the host, never a model argument.
- `storage/sqlite.{Rewrite, RewriteError, rewrite_into, generation}` — the
  offline precise rewrite (pi §2.9) over a **closed** file, and the
  rewrite-generation counter external indexes key their cursors on.
  `rewrite_into` takes two transforms: an entry rewrite for `entries`
  payloads and a value rewrite for register payloads and usage-ledger
  details, because the audit contract covers every store a needle can
  reach. `export_closed(path, to, owner, clock)` is the rewrite's first half
  with no transform: it claims the lease under `owner` (the session-move
  protocol uses `move:<op>`), retires the WAL, takes the `VACUUM INTO` copy,
  clears the copy's `writer_lease` rows and returns the copy's SHA-256 as
  hex. `rewrite_into` calls the same `cut_closed`, so the two cannot drift.
  The claim stays held in the original after a successful export, and the
  same owner may re-cut over its own unexpired claim; any other unexpired
  holder is `RewriteLeaseHeld`. `release_export(path, owner)` deletes the claim
  of that owner from the original, so an aborted move gives the session back at
  once and a finished one frees the file before it is set aside; another
  owner's claim is left alone.
- `storage/internal/branch.Refine` — the shared incremental
  truncate/filter/cursor/limit pipeline, fed page by page by SQLite and
  whole by Memory.
- `storage/exec_ledger` — the executor's execution ledger
  (`docs/design-notes/distributed-runtime.md`, "The execution ledger";
  `protocol-change/078`): one SQLite file per executor, rows keyed by
  session, no process of its own (a later node-level actor owns the single
  connection). Its DDL is `sql/exec_ledger.sql` (embedded as
  `exec_ledger_schema`, with `sql/exec_ledger_releases.sql` as its second
  version, embedded as `exec_ledger_releases_schema`, and `sql/exec_ledger_acks.sql`
  as its third, embedded as `exec_ledger_acks_schema`, and
  `sql/exec_ledger_worktrees.sql` as its fourth, embedded as
  `exec_ledger_worktrees_schema`; `PRAGMA user_version` 4,
  its own `application_id`; an older file gains the tables it lacks when it is
  opened) and its named queries are `src/storage/sql/exec_ledger.sql`, generated into
  `sql.gleam` with the `Ledger*` names. Two tables: `scope(session, workspace,
  incarnation, state open|closing|closed, close_outcome, attach_token)` and
  `call(session, op, step, source_index, incarnation, tool, state
  admitted|terminal|unknown, outcome, outcome_digest, outcome_bytes)`, plus
  `scope_release(session, workspace, incarnation, was, released_at_ms)`, the
  operator release record, and `call_ack(session, op, step, source_index,
  incarnation)`, the acknowledgement tombstones, and `scope_worktree(session,
  workspace, path, branch, state creating|present|kept|removing|removed)`, the
  executor's proof of the Git worktrees it made (protocol-change/095).
  `Ledger` is opaque; `Key` is the planner's call identity;
  `Limits(max_unclean_scopes, max_ledger_bytes)` is passed on every call;
  `ScopeState` is `Open | Closing | Closed(AllRetired | UnknownCleanup(n))`;
  `CallState` is `Admitted | Terminal(outcome) | Unknown | Acked`; `Lookup` is
  `Missing | Found(CallState)`; `Admission` is `Fresh | Existing(CallState)`;
  `Fencing` is `Standing(CallState) | Fenced`; `Stopping` is
  `Stopped | Barred | Untouched(CallState)`;
  `Error` is one closed type (`StaleIncarnation`, `StaleToken`,
  `ScopeNotOpen`, `ScopeClosing`, `UncleanClose`, `NotReleasable`, `CapacityExhausted`,
  `BudgetExhausted`, `DigestMismatch`, `MalformedRow`, ...). Operations:
  `open`, `close`, `attach`, `admit`, `finish`, `mark_unknown`, `query`,
  `query_or_fence`, `stop_or_fence`, `admitted`, `ack`, `begin_close`, `finish_close`, `release` (with
  `Released`, and `releases` listing the `Release` rows), `scope`, and `unacked`, the attach reply's two
  key lists as a read that changes nothing (`Unacked(terminal, unknown)`), for
  a reconciler that must not replace the scope's token to look.
  `summary` (`Summary(scopes, unclean, bytes, unacknowledged)`) is the read an
  executor's report is built from (protocol-change/085): `ScopeCounts(open, closing,
  closed_clean, closed_unknown)`, the scopes that block a reopen as
  `UncleanScope(session, state)` (`Closing`, or `Closed(UnknownCleanup(n))`, ordered
  by session; an open scope holds a slot against the limit but is not listed), the bytes
  against the budget, and the calls nobody has acknowledged. It is four reads and no
  write, on the connection the node-level actor owns, so they describe one state; a scope
  whose state and close outcome disagree is `MalformedRow`. The statements are
  `LedgerScopeStates`, `LedgerUncleanScopes` and `LedgerUnackedCount`, beside the
  existing `LedgerReservedBytes`.

## Relationships

- **Depends on**: `core` (ids, entries, registers, tx, codecs,
  corruption), `sqlight` (the SQLite binding, ADR-002), `simplifile` (the
  rewrite's copy/rename/unlink), `gleam_erlang` + `gleam_otp` (both
  backends are actors), `parrot` (typed catalogue queries, ADR-004),
  `gleam_crypto` (the execution ledger's SHA-256 outcome digest).
- **Depended on by**: `session` (wraps one open handle; owns the migration
  chain and drives the rewrite), `runtime` (the StorageWriter owns it),
  `events` (projections and the search service scan sessions through the
  `Storage` record), `client` (the gateway's catch-up scans), `conformance`
  (the suite and the instrumented simulation store).
- **FFI**: none directly; SQLite reaches the world through `sqlight`.

## Traffic

- **Actor messages** — both backends expose an opaque `Message` and
  serialize everything through one mailbox ("one writer, one queue"):
  `Commit(tx, reply)`, `GetEntries(ids, reply)`,
  `GetRegister(ns, key, reply)`, `GetRegisters(ns, keys, reply)`,
  `ListRegisters(ns, prefix, reply)`,
  `ScanBranch(q, reply)`, `ScanEntries(q, reply)`, `ScanUsage(q, reply)`,
  `Stats(reply)`, `Close(reply)`. Every variant is a call. `sqlite` adds
  lease renewal, driven from `runtime/writer`'s `RenewTick`, and
  `Segments(reply)` for the branch-index diagnostics the conformance suite
  asserts on. `rewrite_into` and `generation` take a **path**, not a
  handle: they are offline operations with no actor involved.
- **Commits**: applies `core/tx.Write` — `InsertEntry`, `InsertUsage`,
  `SetRegister`, `DeleteRegister` — in list order, after evaluating every
  `SeqExpectation`. Assigns `seq` and `ts` at commit; `storage.stamp`
  writes them onto the entry.
- **Registers**: generic over all namespaces; stores `RegisterValue`
  payloads opaquely and returns them with their seq (`Register`). No
  history, no interpretation of `strand.*` / `op.*` payloads.
- **Wire**: the SQLite file schema — write-once `entries` and
  `usage_ledger`, mutable `registers`, `branch_entries` + `branch_meta`,
  a single-row `session` catalog (carrying `storage_version`, the rewrite
  `generation` and the projected `session_id` in its metadata blob, and
  the projected `parent_session_id` in its column), and `writer_lease`.
  `storage_version` is 1.

## Invariants

- **A failed `sqlite3_open` is a node-wide fault, not a local one.**
  `esqlite3_nif:open/1` closes the connection SQLite hands back on an open
  failure and then releases the NIF resource without clearing the pointer, so
  the resource destructor closes it a second time. The second close frees
  memory SQLite may since have given to a live connection, whose next
  statement then answers `SQLITE_MISUSE`; the corruption lands on whichever
  connection is handed the freed block. Every caller that opens a database
  at a host-supplied path therefore goes through
  `sqlite_policy.refusing_unopenable_path` first, which refuses a directory in
  the database's place and a missing parent directory. A missing file stays
  allowed, because a first open creating its database is what the plane relies
  on. A read-only open adds that refusal and uses
  `sqlite_policy.refusing_unreadable_path`: `mode=ro` never creates the file,
  so a registered session file that has since been deleted or moved is a
  `SQLITE_CANTOPEN` and therefore node-wide damage. `history_source.acquire`
  and `sqlite.read_entry` judge the decoded path before building their `file:`
  URI, which the shared rule declines to reason about. This is a third defect
  in the binding, distinct from the two ADR-002 and issue #247 already record
  (private query statements retained on close, and the untotal `'$busy'`
  atom), and it is present on upstream master; the upstream fix is one line,
  setting `conn->db = NULL` after the close on the open-failure path in
  `esqlite3_nif.c`. Issue #247 owns the decision to fork the dependency or
  retire it.

- **Stable identity is not a credential.** Principal IDs and current display
  names are stored independently of active/revoked credential digests. Plaintext
  bearer tokens never enter access SQL. The caller must supply SHA-256 hashes
  of cryptographically random tokens; validating a 64-hex-byte representation
  does not prove entropy. Revoked digests remain tombstones and cannot be
  reassigned or reactivated. Rotation is one immediate transaction, so a failed
  replacement leaves the previous credential active.
- **Invitation retries do not mint new identities or credentials.** A caller
  chooses its recovery ID before sending. Existing principal IDs always
  conflict, including after revocation. Explicit member rotation recovers a
  lost successful reply without reusing any tombstoned digest. Invitation and
  rotation roll back all preceding writes if a later insertion fails.
- **A credential has a kind, and every lookup names it.** Catalogue version 6
  adds `kind` (`bearer` or `browser`, default `bearer`, so every existing row
  keeps its meaning) and the nullable `issued_at_ms` and `last_resumed_ms` to
  `access_credentials` (protocol-change/065); version 7 adds the nullable
  `expires_at_ms` and `issued_by`. The kind travels with the digest: the opaque
  `Digest` is made as a `Bearer` by `credential_digest`, which every wire path
  uses, or as a `Browser` by `browser_digest`, which only the login code uses,
  and `access.authenticate` and `access.claim` read the kind from it.
  `AccessCredential` is `WHERE digest = ? AND kind = ?`, so a browser login's
  row, keyed by the digest of a public identifier, is absent to every bearer
  lookup, and no caller can omit or choose the kind separately from the digest
  it holds. Digest reuse checks ask both kinds (`held`, `unused`), because the
  digest is one primary key. The paths that enroll a member's own credential
  (`bootstrap_owner`, `create_member`, `DigestEnrollment`, `rotate_credential`)
  refuse a `Browser` digest. `PrincipalActiveCredential` counts `bearer` rows
  only, so the listing keeps reporting the bearer or the claim and a login is
  counted beside it (`Listing.logins`). `ActiveMemberCredentials`, which is
  `claim`'s rule-3 check, counts rows of either kind: a member whose only
  credential is a login binds no claim.
- **A claim authenticates nothing and binds once.** Catalogue version 4 adds
  `access_claims`: the SHA-256 of each claim token, its member, a wall-clock
  expiry, and `open`, `claimed` or `void`. The digest never enters
  `access_credentials`, and `authenticate` never reads `access_claims`. A
  member has either one open claim and no active credential, or no open claim;
  a partial unique index holds the first half, and rotation and revocation void
  the open claim before touching credentials. `claim` makes every refusal
  before any write: void or unknown, then a claimed row (the same success only
  for the digest it bound, while that credential is active), then expiry, the
  claim's own digest (which would make the chat-log string a bearer), a digest
  already present in any state, and a member that already holds a credential.
  Claim rows are never deleted, so a spent or voided claim cannot be re-bound.
  Digest comparisons are injected (`equal`): the daemon passes a constant-time
  one, and this package has no crypto dependency.
- **There is one durable owner.** A partial unique index enforces the single
  owner row. Bootstrap retries require an active credential already belonging
  to that owner; a missing, malformed, revoked, or unrelated token cannot reset
  ownership. A display-name change preserves principal identity, and readers
  can snapshot the current name without rewriting historical origins.
- **Membership is session-scoped.** `(principal_id, session_id)` is the indexed
  membership key. Operator and observer are explicit roles, not fallback values;
  a missing row grants nothing. Even owner authorization checks that the session
  exists. Foreign keys and DAL validation reject dangling references. Reads
  totally decode persisted principal kinds, credential states, and roles; an
  unknown value refuses access. No access API performs an unbounded list.
- **Catalogue metadata never opens a conversation.** Listing, request-key
  lookup, and workspace defaults read only the separate catalogue file.
  A default may name a reservation; it proves neither initialization nor
  runtime liveness. Reads reject dangling or cross-workspace defaults, and
  writes validate the target workspace before changing the mapping.
  The caller serializes
  metadata access under the daemon lifetime lock. Reservations survive
  restart without taking session leases or executing recovery. Canonical
  paths and authorization are the daemon's responsibility.
- **Actor retirement follows successful close.** `sqlite.retire_closed`
  refuses an open connection or retained close error, then observes normal
  actor exit before returning success. Ordinary `Storage.close` keeps its
  idempotent contract and does not retire the actor.
- **Snapshot bounds precede payload reads.** Capture admits at most 1,024 cells
  and 1 MiB of encoded metadata, including identifiers and referenced cells.
  SQL preflights identifier and payload lengths before transferring them to
  the BEAM. Pages contain at most 100 entry descriptors; fragments contain at
  most 190 KiB; a record above 32 MiB is refused before its payload is fetched.
  These are representation bounds, not a VM RSS limit. The memory backend
  already owns decoded entries and serializes one selected entry for slicing.
  A `KeyPage` accounts only its indexed key window, so metadata outside that
  page cannot exhaust its budget. The SQLite budget and header queries share
  the capture transaction and both apply the prefix, cursor and limit before
  returning data. Memory walks existing keys with a bounded retained window
  and serializes only the selected values. A selected oversized cell remains
  an explicit refusal rather than a truncated or omitted record.
- **The snapshot cut outlives no transaction.** SQLite captures mutable cells,
  stats and `next_seq` in one short deferred transaction. Later pages stay
  below that cut and read write-once entries. The gateway, not storage, owns
  incarnation checks, transfer credit, authorization and socket deadlines.
  Metadata itself can exceed one 256 KiB wire frame and must also be chunked.
- **A snapshot timeout is not cancellation.** The read may remain queued or
  running, and its eventual reply may enter the caller's mailbox. The original
  gateway/session must fail without retrying or admitting further reads.
  Session custody must drain the original storage actor or retain
  RecoveryBlocked before reopening it. The exchange owns only its monitor,
  which is released on every outcome; it neither kills nor replaces storage.
- **All-or-none commits.** Validation completes before any state is
  replaced; a failed commit applies nothing and consumes no seq. Seqs are
  strictly increasing per session; gaps are legal.
- **Transaction intent is explicit, not inferred from generated cardinality.**
  Catalogue pages and compound default reads use `BEGIN DEFERRED`; they read a
  coherent snapshot without reserving the writer. So does `access.authorization`,
  whose three lookups answer one question about authority and must see one state
  of the world without depending on the daemon's lifetime lock. Catalogue
  mutations and access changes use `BEGIN IMMEDIATE`, including read-then-write
  operations. A generated `:many` query is not necessarily read-only: writes can
  return rows.
- **The journal mode is verified, never assumed.** A journal change SQLite
  declines is reported as the mode the database kept, not as an error, and an
  exec discards that row. `configure_database` reads it and fails unless it
  matches the requested mode, accepting only the `memory` an in-memory database
  answers with. Without that check a session could run in rollback-journal mode
  while every caller believed it had readers-alongside-one-writer.
- **A snapshot prefix selection is an index range, not a namespace scan.**
  `snapshot_sqlite` computes the prefix's successor in Gleam and the generated
  queries bound `registers(ns, key)` with `key >= @prefix AND key <
  @prefix_upper`, so the per-row JSON predicate only runs inside the prefix
  window. An empty successor means the prefix has none — it is empty, or all
  maximum code points — and the range stays open above, which a BLOB upper bound
  expresses because every BLOB sorts after every TEXT. Prefixes stay literal:
  nothing in them is a pattern, so nothing needs escaping.
- **A register listing by prefix is a byte range too.** `sqlite`'s
  `list_registers` bounds `registers(ns, key)` with `key >= prefix AND key <
  prefix || 0xFF`, a byte no UTF-8 text contains, so SQLite and the memory
  backend agree on every prefix. Never write it as a `LIKE`: that folds ASCII
  case and stops at a NUL, and `api.delete_reserved_prefix` deletes what the
  listing returns.
- **A test that opens a real database owns a scratch directory.**
  `support/fixtures.scratch` deletes the directory, proves it absent, and
  recreates it, so an interrupted run cannot leave a `-wal`/`-shm` sibling that
  makes the next open see the database as locked (issue #119). Deleting the
  `.db` alone is not enough, and a fixture must not depend on the journal mode
  a previous run left behind.
- **Every session write transaction opens with `BEGIN IMMEDIATE`.** Allocating the
  seq range reads `session.next_seq` before writing it, so every commit
  reads before it writes; a deferred `BEGIN` takes a read snapshot it
  cannot upgrade, and `busy_timeout` cannot rescue that.
- **The writer lease is the single-writer rule.** WAL lets two processes
  alternate writes to one file; the lease makes "one process owns one
  session" enforced rather than assumed. `open` acquires expiring fenced
  ownership and may steal an expired lease with a bumped fence; every
  commit renews it; a commit whose `(owner_id, fence)` no longer matches
  fails `tx.LeaseLost(held_by:)` — naming the thief when the row names
  one, `None` when the row was cleared — and applies nothing; `close`
  deletes only its own pair, so a stale owner cannot release its
  replacement. The condition is a value rather than a `Faulted` reason
  string precisely because its remedy is opposite to every other commit
  failure's: reopen, never retry (`protocol-change/005`). The read path
  still flattens it, since `StorageError` has no lease vocabulary —
  `renew_lease` reports `BackendFault(tx.describe_lease_loss(..))`, which
  is what stops the runtime's writer.
- **Branch reads never fall back to a table scan or parent walk.**
  `scan_branch` drives from `branch_entries` via a `CROSS JOIN` that forces
  the join order and pages segment windows. `scan_branch_plan` exposes
  `EXPLAIN QUERY PLAN` so the conformance suite fails on any
  `TEMP B-TREE FOR ORDER BY` or entries-scan regression — the query plan is
  an enforced contract, not a performance note.
  Kind-filtered pages use the covering `ix_be_type` index to exclude unrelated
  payloads before fetching or decoding them. Stops are still resolved on the
  unfiltered path before window clipping, then kind filtering, cursor and limit
  retain their existing semantics. Custom-type filtering remains in the pure
  pipeline. Matching payloads still undergo total decoding; excluded payloads
  are not validated, just as rows beyond a stop, cursor or limit are not.
- **Writing an entry or usage row under an existing id is corruption**, not
  an update. Entry and usage ids share one namespace.
- **Register semantics**: set replaces, delete removes, delete-absent is a
  no-op, no history. A delete consumes a seq like any other write.
- **CAS is evaluated before anything applies.** Each `SeqExpectation` names
  the register seq the committer computed against (`None` = must not
  exist); any mismatch returns `StaleExpectation` with nothing applied.
  CAS-only commits (empty writes, non-empty expectations) are legal.
- **Parent-must-exist is enforced at commit**; in-transaction parents work
  because writes apply in order.
- **Close is idempotent** (pi §1.5): a sealed handle answers handle-closed
  on reads and faulted on commits rather than crashing. SQLite retains
  its original close result, including a failed lease deletion; a retry
  cannot turn that failure into permission to replace the writer. Both
  close and failed-open lease cleanup use the binding's busy-total exec
  path, with the owner quoted as a literal and the fence matched exactly.
- **Stats equal the ledger sum after every commit** — the conformance suite
  asserts it at each transaction, not just at the end. `store_model_test`
  asserts it again after every command of a random sequence.
- **Memory is the model for SQLite, and a `statem` property holds them to it.**
  `test/storage/store_model_test.gleam` generates command sequences (commits of
  entries, usage rows, register writes and CAS guards, deliberately failing
  commits, every scan, register reads, close-and-reopen of the file) and runs
  each against a fresh SQLite file with the pure `MemoryState` threaded beside
  it, so every answer must equal the model's. Commands name entries by an index
  modulo the committed count and bounds by `SeqOf(index, shift)`, which lands a
  scan cursor or range on a real entry's seq, where an off-by-one lives. The
  `statem` model is only the committed-entry count; the oracle is in the system
  under test. Violation tags say which family broke: `commit-diverges`,
  `commit-rule`, `cas-order` (a stale guard must be named before a bad write),
  `seq-order`, `register-last-write`, `stats-diverge`, `stats-ledger`,
  `entries-diverge`, `usage-diverge`, `register-diverge`, `scan-diverges`,
  `heads-project-entries`, `branch-chain` (an unfiltered scan from a tip is its
  ancestor chain, computed from the test's own parent table). A census test
  asserts the generator draws every family. When a change makes memory and
  SQLite disagree, read the shrunk sequence before touching either side.
- **A version is migrated or refused, never misread — and a refusal writes
  nothing.** Open runs in refuse-before-write order: one `BEGIN IMMEDIATE`
  admission transaction reads the stored version, refuses a newer file or
  an uncovered older one (`UnsupportedVersion(found, supported)`) or a held
  lease with the file byte-untouched, and otherwise claims the lease;
  schema DDL, the migration chain, and the WAL journal switch run only
  after that, under the lease (pi §2.8). A step's `statements` and its
  version bump commit in one transaction. The same admission transaction
  serializes racing creators, so N concurrent opens of a fresh path write
  exactly one catalog row and every loser gets an in-band `OpenError`.
- **The precise rewrite is the sole sanctioned exception to "entries are
  never modified"** (pi §2.9), and it is offline: an unexpired writer lease
  refuses it with `RewriteLeaseHeld`. The rewrite then *claims and holds*
  the lease in the original under the reserved owner `"rewrite"` for its
  whole duration — a concurrent open is refused `LeaseHeld` instead of
  committing into a file the swap would discard — and re-verifies the
  claim immediately before the rename, aborting if it was stolen. It works
  on a `VACUUM INTO` copy and only an atomic rename replaces the original,
  so every failure path leaves the original file's content untouched (and
  releases the lease).
- **A rewrite must leave no erased bytes behind.** The source's WAL is
  retired *before* the copy is taken (a verified TRUNCATE checkpoint —
  SQLite would replay any matching WAL into the swapped-in file on the
  next open, resurrecting the erased text), the copy is vacuumed so
  replaced content does not survive in free pages, and the leftover
  `-wal`/`-shm` siblings are unlinked after the swap with failures
  *propagated*, never discarded. The transforms reach entries, register
  payloads, and usage details alike — the audit contract is that the
  erased string appears nowhere in the new file's raw bytes.
- **A rewrite preserves each entry's id, parent, and kind**; a transform
  that moves an entry, or reports corruption, aborts the whole rewrite with
  nothing swapped. Every rewrite bumps the `generation` counter, which is
  how an external index (WP-K search) learns its cursors are invalid;
  `generation` reads it without taking the lease, and never conjures a file
  that does not exist.
- **`current` is the admission check as a read.** `exec_ledger.current` and
  `current_incarnation` apply `admit`'s scope, incarnation and token
  comparison without a call row, for requests that need the fence and insert
  nothing (the host's evolution arms). They share `require_current` with
  `admit`, so the refusals and their order cannot drift apart.
- **The execution ledger decides in the transaction that writes.** Every
  `exec_ledger` write runs in `BEGIN IMMEDIATE`, and `admit` compares the
  request's incarnation and attach token **by value** against the stored scope
  inside the transaction that inserts the call row. A stale runtime's `Run`
  is therefore refused by content whatever order the network delivered it
  in, and two connections racing one key produce exactly one `Fresh`. Remove
  the token comparison and the stale-token test fails, as does the `statem`
  sequence property in `exec_ledger_test` (tag `stale-admitted`), which checks
  every random operation against a model of scopes, tokens and call rows.
- **`query_or_fence` settles a missing row in the transaction that finds it.**
  The recovery of a call that must not run twice calls it instead of `query`:
  an existing row is returned as `Standing`, and no row becomes a `terminal`
  row carrying the caller's did-not-start outcome (tool `(fence)`), after which
  `admit` for that key returns `Existing(Terminal)` and never `Fresh`. It checks
  the scope exists and is at the caller's incarnation, not the attach token (the
  only thing it writes is that the call did not run), and skips the byte budget
  (one short outcome per orphaned call, retired by `ack`). A fence that inserts
  nothing fails `a_fence_with_no_row_inserts_a_terminal_row_and_blocks_admission_test`.
  The default ledger budget is 512 MiB: sixteen live calls reserve 16 MiB each,
  and the rest is room for unacknowledged results.
- **An `ack` retires the row and leaves a tombstone.** `ack` deletes a `terminal`
  or `unknown` row, releases its bytes, and writes a `call_ack` row for the key
  (schema version 3, `sql/exec_ledger_acks.sql`). A key with a tombstone reads as
  `CallState.Acked`, `admit` returns `Existing(Acked)` for it and never `Fresh`,
  and `query_or_fence` returns `Standing(Acked)`. That makes a key admitted once
  in an incarnation never start again in it. Nothing else orders a late `Run`
  after the acknowledgement: a runtime restart inside one open keeps the attach
  token, recovery's fence from a new process can overtake the dead process's
  `Run`, and the acknowledgement follows the fence. Tombstones hold no outcome or
  bytes, are not in the byte budget, and are dropped by `forget_acks` when the
  scope reopens, when `finish_close` records `AllRetired`, and in `release`; a
  scope closed with unknown cleanup keeps them. `ack` deletes only `terminal` and
  `unknown` rows, so a misdirected ack cannot discard a live run's reservation,
  and an attach reply lists a session's unacknowledged `terminal` and `unknown`
  keys so a lost ack cannot leak a row forever. Deleting the row without the
  tombstone fails `an_acknowledged_key_is_never_admitted_again_in_its_incarnation_test`
  and the P model's `tcDefectLateRun`.
- **`stop_or_fence` bars a missing key in the transaction that finds it.** It
  is the ledger half of `StopExecution`, sent when a background execution's
  record closes (protocol-change/078 addendum). An `admitted` row becomes
  `unknown` (`Stopped`) and its bytes are released; a key with no row is
  inserted `admitted` with no bytes and marked `unknown` at once (`Barred`), so a
  start that a dead worker sent before the record closed finds the key taken and
  never runs the program; a running row admitted under another `tool`, such as
  a live tool call, and any settled row are reported `Untouched`. It checks the
  incarnation, not the attach token, because the only thing it writes is that
  the program must not run. `admitted(ledger, session, tool)` lists the keys of
  the session's admitted rows for one tool, which is how the host reports the
  executions still running to the owner port's reconciler. A stop that inserts
  nothing for a missing key fails
  `a_stop_with_no_row_bars_the_key_from_a_later_start_test`
  and the P model's mutant `M8-stop-does-not-fence`.
- **Worktree records are separate from the scope's life.** `Tree` rows are
  keyed by session, written by `record_tree` before the command that changes the
  disk and never deleted: a `Removed` row is what lets a reopen recreate the tree
  from the branch. They are read and written from `connect`, a second connection
  that recovers and migrates nothing and refuses a file not at the current
  version (`Unsupported`), because the host's connection belongs to the host actor
  and the plane builds in a process of its own. `Summary.trees` counts them by
  state. The executor removes only a directory a row names and never a branch.
- **`exec_ledger.open` is restart recovery, so one opener per VM.** It turns
  every `admitted` row into `unknown` and nothing turns one back; a second
  `open` while runs are in flight would mark them lost. The node-level actor is
  the only opener among daemons. `open` itself takes no lock; the executor daemon
  holds the state directory's endpoint reservation for its VM's life, and
  `loomd executor release`, the only other opener, takes the same reservation
  first and refuses to run beside a daemon. `release_processes_gone` is `release`
  that also takes an `Open` scope, for the operator's `--processes-gone`; the
  `scope_release` row's `was` is then `open`. A call still `admitted` at close is
  the actor's to settle (`finish` or `mark_unknown`); `finish_close` does not
  look for it.
- **Scope rules.** A session has one scope (`attach` refuses a second
  workspace, so a call key finds its scope without a workspace). Reopen needs
  `Closed(AllRetired)` and exactly `incarnation + 1`; `UnknownCleanup` never
  reopens by itself. `release` is the one exit, taken by an operator: it moves
  a `Closing` or `Closed(UnknownCleanup)` scope to `Closed(AllRetired)` and
  writes the `scope_release` row in the same transaction, and it refuses an
  `Open` scope and a clean one (`NotReleasable`). At most `max_unclean_scopes` (16) scopes may be anything but
  `Closed(AllRetired)`, and a clean close frees its slot immediately.
- **The ledger byte budget** is `sum(outcome_bytes)` over `admitted` (the
  reservation) and `terminal` (the real size) rows plus the new reservation,
  against `max_ledger_bytes`; `finish` shrinks the reservation, `ack` and
  `mark_unknown` release it.
- **Every decoded ledger row is total.** The state and close-outcome columns
  decode together, a `terminal` row's outcome must match its SHA-256 digest
  and recorded size (`DigestMismatch`), and a state that fits no variant is
  `MalformedRow`. Nothing defaults.
- **`exec_ledger_schema`, `exec_ledger_releases_schema`,
  `exec_ledger_acks_schema` and `exec_ledger_worktrees_schema` are generated**
  from `sql/exec_ledger.sql`, `sql/exec_ledger_releases.sql`,
  `sql/exec_ledger_acks.sql` and `sql/exec_ledger_worktrees.sql` by `make gen-sql`, and
  the ledger's `Ledger*` queries are in the generated `sql.gleam`;
  `exec_ledger_test` checks each embedded schema against its file. An older
  build refuses a version 4 file as `Unsupported`.
- **A read with neighbours is lease-free and identity-checked.**
  `sqlite.read_entries_around` reads an entry and up to 5 `seq` neighbours
  each side through the same read-only connection that `read_entry` uses.
  `storage/internal/history_source.before` and `snapshot_sqlite.before` return
  the descriptors committed just below a sequence, oldest first, clamped to
  the cut.

## Deep Docs

- [docs/design-notes/distributed-runtime.md](../../docs/design-notes/distributed-runtime.md)
  — "The execution ledger" and "Incarnations, close and reopen": the rulings
  `storage/exec_ledger` implements.

- [docs/architecture/durability.md](../../docs/architecture/durability.md) —
  the plane in full: the three stores, the segmented index, query plans as
  contract, crash behavior.
- [docs/adr/002-sqlite-binding.md](../../docs/adr/002-sqlite-binding.md) —
  why `sqlight`.
- [docs/spec-gaps.md](../../docs/spec-gaps.md) — "From WP-B/T": the two
  extra indexes, actor-per-backend, close idempotence, CAS-only commits.
  "From WP-C-full": rewrite scope, the memory backend's absent
  generation counter.
- [Root CLAUDE.md](../../CLAUDE.md) — repo ground rules and the doc graph.

## Usage totals and measurement evidence (protocol 081)

`empty_usage` delegates to the no-consumption identity in `core/accounting`.
`add_usage` shares that module's numeric and evidence addition, so in-memory
and SQLite stats agree about incomplete estimates and mixed rate bases.
No SQL column changes: usage evidence stays in its encoded payload and the
request's bounded final-attempt metadata stays in `UsageRow.details`.
Signed historical reconciliation deltas remain readable. A fork copies
conversation entries but begins with an empty usage ledger.

## Lease-free entry scan (protocol 087)

`sqlite.scan_entries_at` is the lease-free, identity-checked entry scan; the
caller's query carries the limit. `sqlite.scan_strand_at` is the same read of one strand's branch from its own leaf. `sqlite.list_registers_at` is the same read
for one register namespace and key prefix (the proposal queue's listing).
`sqlite.usage_at` is the same read of what a session has used in all, from its own row.

JSON byte boundaries use `json_codec` (ADR-023): OTP on Erlang, the pure
reference on JavaScript. Native refusals retain complete core corruption
reports. Typed register/entry decoders and fresh SQL/cache validation remain
unchanged; exact persisted bytes still determine decode reuse.

## Reading a register of a file no writer holds (protocol 135)

`sqlite.register_in_file(path:, ns:, key:)` reads one register through a
read-only, immutable connection: no lease, no journal-mode switch, no
migration, so the file is byte for byte what it was. A write-ahead log beside
the file is not read, so it is for a standalone file such as a received move
copy. `client/session_insight/arrival` uses it to decide whether an imported
session carries an insights switch to turn off.
