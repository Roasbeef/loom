-- Static catalogue queries. Keep ASCII-only for parrot's byte slicing.

-- name: InitializeCatalogueRevision :exec
INSERT INTO catalogue_meta (singleton, revision) VALUES (1, 0);

-- name: FindRegistrations :many
SELECT session_id, path, workspace, name, configuration, created_at, request_key, state, profile, model, executor, pool
FROM catalogue_sessions
WHERE session_id = ? OR request_key = ? OR path = ?;

-- name: InsertRegistration :exec
INSERT INTO catalogue_sessions
  (session_id, path, workspace, name, configuration, created_at, request_key, state, profile, model, executor, pool)
VALUES (?, ?, ?, ?, ?, ?, ?, 'reserved', ?, ?, ?, ?);

-- name: SeedRegistrationExecutor :exec
UPDATE catalogue_sessions SET executor = ?
WHERE session_id = ? AND pool != '' AND executor = '';

-- name: ConfirmRegistration :exec
UPDATE catalogue_sessions SET state = 'saved' WHERE session_id = ?;

-- name: SetRegistrationProfile :exec
UPDATE catalogue_sessions SET profile = ? WHERE session_id = ?;

-- name: RegistrationDisplayName :many
SELECT name FROM catalogue_session_names WHERE session_id = ?;

-- name: RegistrationSubtitle :many
SELECT subtitle FROM catalogue_session_subtitles WHERE session_id = ?;

-- name: InsertRegistrationSubtitle :exec
INSERT INTO catalogue_session_subtitles (session_id, subtitle) VALUES (?, ?)
ON CONFLICT(session_id) DO NOTHING;

-- name: DeleteSessionSubtitle :exec
DELETE FROM catalogue_session_subtitles WHERE session_id = ?;

-- name: SetRegistrationDisplayName :exec
INSERT INTO catalogue_session_names (session_id, name) VALUES (?, ?)
ON CONFLICT(session_id) DO UPDATE SET name = excluded.name;

-- name: RegistrationPage :many
SELECT s.session_id, s.path, s.workspace, CAST(COALESCE(n.name, s.name) AS TEXT) AS name,
       s.configuration, s.created_at, s.request_key, s.state, s.profile, s.model, s.executor, s.pool, t.subtitle
FROM catalogue_sessions AS s
LEFT JOIN catalogue_session_names AS n ON n.session_id = s.session_id
LEFT JOIN catalogue_session_subtitles AS t ON t.session_id = s.session_id
WHERE s.session_id > @after
  AND EXISTS (SELECT 1 FROM catalogue_session_archives AS a
              WHERE a.session_id = s.session_id) = CAST(@archived AS INTEGER)
ORDER BY s.session_id
LIMIT 100;

-- name: CatalogueRevision :one
SELECT revision FROM catalogue_meta WHERE singleton = 1;

-- name: MemberRegistrationPage :many
SELECT s.session_id, s.path, s.workspace, CAST(COALESCE(n.name, s.name) AS TEXT) AS name, s.configuration,
       s.created_at, s.request_key, s.state, s.profile, s.model, s.executor, s.pool, t.subtitle
FROM access_memberships AS m
JOIN catalogue_sessions AS s ON s.session_id = m.session_id
LEFT JOIN catalogue_session_names AS n ON n.session_id = s.session_id
LEFT JOIN catalogue_session_subtitles AS t ON t.session_id = s.session_id
WHERE m.principal_id = ? AND s.session_id > ?
  AND m.role IN ('operator', 'observer')
  AND NOT EXISTS (SELECT 1 FROM catalogue_session_archives AS a
                  WHERE a.session_id = s.session_id)
ORDER BY s.session_id
LIMIT 100;

-- name: IncrementCatalogueRevision :exec
UPDATE catalogue_meta SET revision = revision + 1 WHERE singleton = 1;

-- name: WorkspaceDefault :many
SELECT session_id FROM catalogue_defaults WHERE workspace = ?;

-- name: SetWorkspaceDefault :exec
INSERT INTO catalogue_defaults (workspace, session_id) VALUES (?, ?)
ON CONFLICT(workspace) DO UPDATE SET session_id = excluded.session_id;

-- name: DeleteSessionDefault :exec
DELETE FROM catalogue_defaults WHERE session_id = ?;

-- name: DeleteSessionMemberships :exec
DELETE FROM access_memberships WHERE session_id = ?;

-- name: DeleteSessionDomain :exec
DELETE FROM catalogue_domain_sessions WHERE session_id = ?;

-- name: DeleteSessionDisplayName :exec
DELETE FROM catalogue_session_names WHERE session_id = ?;

-- name: DeleteRegistration :exec
DELETE FROM catalogue_sessions WHERE session_id = ?;

-- name: SessionArchive :many
SELECT session_id FROM catalogue_session_archives WHERE session_id = ?;

-- name: ArchiveSession :exec
INSERT INTO catalogue_session_archives (session_id) VALUES (?);

-- name: RestoreSession :exec
DELETE FROM catalogue_session_archives WHERE session_id = ?;

-- name: RecentFolders :many
SELECT seq, workspace FROM catalogue_recent_folders ORDER BY seq DESC;

-- name: InsertRecentFolder :exec
INSERT INTO catalogue_recent_folders (workspace) VALUES (?);

-- name: DeleteRecentFolder :exec
DELETE FROM catalogue_recent_folders WHERE workspace = ?;

-- name: ForgetRecentFolder :exec
DELETE FROM catalogue_recent_folders WHERE seq = ?;

-- name: TrimRecentFolders :exec
DELETE FROM catalogue_recent_folders
WHERE seq NOT IN (SELECT seq FROM catalogue_recent_folders ORDER BY seq DESC LIMIT ?);

-- name: SessionMove :many
SELECT op, peer, state FROM catalogue_session_moves WHERE session_id = ?;

-- name: InsertSessionMove :exec
INSERT INTO catalogue_session_moves (session_id, op, peer, state) VALUES (?, ?, ?, ?);

-- name: FinishSessionMove :exec
UPDATE catalogue_session_moves SET state = 'moved'
WHERE session_id = ? AND op = ? AND state = 'moving';

-- name: AbortSessionMove :exec
DELETE FROM catalogue_session_moves
WHERE session_id = ? AND op = ? AND state = 'moving';

-- name: DeleteSessionMove :exec
DELETE FROM catalogue_session_moves WHERE session_id = ?;

-- name: MovingSessions :many
SELECT session_id, op, peer FROM catalogue_session_moves
WHERE state = 'moving' ORDER BY session_id;

-- name: AllSessionMoves :many
SELECT session_id, op, peer, state FROM catalogue_session_moves ORDER BY session_id;

-- name: SessionDeletion :many
SELECT session_id FROM catalogue_session_deletions WHERE session_id = ?;

-- name: InsertSessionDeletion :exec
INSERT OR IGNORE INTO catalogue_session_deletions (session_id) VALUES (?);

-- name: DeleteSessionDeletion :exec
DELETE FROM catalogue_session_deletions WHERE session_id = ?;

-- name: DeletingSessions :many
SELECT session_id FROM catalogue_session_deletions ORDER BY session_id;

-- name: DelegateSession :many
SELECT session_id, last_contact_ms, state FROM catalogue_delegate_sessions
WHERE spawner = ? AND parent_session = ?;

-- name: DelegateOfSession :many
SELECT spawner, parent_session, last_contact_ms, state FROM catalogue_delegate_sessions
WHERE session_id = ?;

-- name: AllDelegateSessions :many
SELECT spawner, parent_session, session_id, last_contact_ms, state FROM catalogue_delegate_sessions
ORDER BY session_id;

-- name: CountDelegateSessions :one
SELECT COUNT(*) FROM catalogue_delegate_sessions WHERE spawner = ?;

-- name: InsertDelegateSession :exec
INSERT INTO catalogue_delegate_sessions (spawner, parent_session, session_id, last_contact_ms)
VALUES (?, ?, ?, ?);

-- name: TouchDelegateSession :exec
UPDATE catalogue_delegate_sessions SET last_contact_ms = ?
WHERE spawner = ? AND parent_session = ?;

-- name: DeleteDelegateSession :exec
DELETE FROM catalogue_delegate_sessions WHERE session_id = ?;

-- name: SetDelegateSessionState :exec
UPDATE catalogue_delegate_sessions SET state = ? WHERE session_id = ?;

-- name: InsertRemoteRelease :exec
INSERT OR IGNORE INTO catalogue_remote_releases (parent_session, orchestrator, written_ms)
VALUES (?, ?, ?);

-- name: AllRemoteReleases :many
SELECT parent_session, orchestrator, written_ms FROM catalogue_remote_releases
ORDER BY parent_session, orchestrator;

-- name: DeleteRemoteRelease :exec
DELETE FROM catalogue_remote_releases WHERE parent_session = ? AND orchestrator = ?;

-- name: AddSpawnerSpend :exec
INSERT INTO catalogue_spawner_spend (spawner, hour_bucket, tokens, spawns)
VALUES (?, ?, ?, ?)
ON CONFLICT (spawner, hour_bucket) DO UPDATE
SET tokens = tokens + excluded.tokens, spawns = spawns + excluded.spawns;

-- name: SpawnerSpendSince :many
SELECT hour_bucket, tokens, spawns FROM catalogue_spawner_spend
WHERE spawner = ? AND hour_bucket >= ?
ORDER BY hour_bucket;

-- name: PruneSpawnerSpend :exec
DELETE FROM catalogue_spawner_spend WHERE spawner = ? AND hour_bucket < ?;

-- name: StartFailure :many
SELECT reason, failed_at FROM catalogue_start_failures WHERE session_id = ?;

-- name: UpsertStartFailure :exec
INSERT INTO catalogue_start_failures (session_id, reason, failed_at) VALUES (?, ?, ?)
ON CONFLICT(session_id) DO UPDATE SET reason = excluded.reason, failed_at = excluded.failed_at;

-- name: DeleteStartFailure :exec
DELETE FROM catalogue_start_failures WHERE session_id = ?;

-- name: RelayedByRequest :many
SELECT spawner, session_id, created_at FROM catalogue_relayed_sessions
WHERE request_id = ?;

-- name: RelayedOfSession :many
SELECT spawner, request_id, created_at FROM catalogue_relayed_sessions
WHERE session_id = ?;

-- name: CountRelayedHeld :one
SELECT COUNT(*) FROM catalogue_relayed_sessions AS r
LEFT JOIN catalogue_session_archives AS a ON a.session_id = r.session_id
WHERE r.spawner = ? AND a.session_id IS NULL;

-- name: CountRelayedSince :one
SELECT COUNT(*) FROM catalogue_relayed_sessions
WHERE spawner = ? AND created_at > ?;

-- name: InsertRelayedSession :exec
INSERT INTO catalogue_relayed_sessions (request_id, spawner, session_id, created_at)
VALUES (?, ?, ?, ?);

-- name: DeleteRelayedSession :exec
DELETE FROM catalogue_relayed_sessions WHERE session_id = ?;

-- name: RelayedFirstPage :many
SELECT r.request_id, r.session_id, r.created_at,
       CAST(COALESCE(n.name, s.name) AS TEXT) AS name,
       s.workspace, s.executor, s.pool,
       CAST(EXISTS (SELECT 1 FROM catalogue_session_archives AS a
                    WHERE a.session_id = r.session_id) AS INTEGER) AS archived
FROM catalogue_relayed_sessions AS r
JOIN catalogue_sessions AS s ON s.session_id = r.session_id
LEFT JOIN catalogue_session_names AS n ON n.session_id = r.session_id
WHERE r.spawner = ?
  AND NOT EXISTS (SELECT 1 FROM catalogue_session_archives AS h
                  WHERE h.session_id = r.session_id)
ORDER BY r.session_id DESC
LIMIT ?;

-- name: RelayedPageAfter :many
SELECT r.request_id, r.session_id, r.created_at,
       CAST(COALESCE(n.name, s.name) AS TEXT) AS name,
       s.workspace, s.executor, s.pool,
       CAST(EXISTS (SELECT 1 FROM catalogue_session_archives AS a
                    WHERE a.session_id = r.session_id) AS INTEGER) AS archived
FROM catalogue_relayed_sessions AS r
JOIN catalogue_sessions AS s ON s.session_id = r.session_id
LEFT JOIN catalogue_session_names AS n ON n.session_id = r.session_id
WHERE r.spawner = ? AND r.session_id < ?
  AND NOT EXISTS (SELECT 1 FROM catalogue_session_archives AS h
                  WHERE h.session_id = r.session_id)
ORDER BY r.session_id DESC
LIMIT ?;

-- name: ProjectById :many
SELECT project_id, workspace, router_session, ledger_path, state, created_ms
FROM catalogue_projects WHERE project_id = ?;

-- name: ProjectByWorkspace :many
SELECT project_id, workspace, router_session, ledger_path, state, created_ms
FROM catalogue_projects WHERE workspace = ?;

-- name: AllProjects :many
SELECT project_id, workspace, router_session, ledger_path, state, created_ms
FROM catalogue_projects ORDER BY project_id;

-- name: InsertProject :exec
INSERT INTO catalogue_projects (project_id, workspace, router_session, ledger_path, state, created_ms)
VALUES (?, ?, ?, ?, ?, ?);

-- name: SetProjectState :exec
UPDATE catalogue_projects SET state = ? WHERE project_id = ?;

-- name: InsertProjectWorker :exec
INSERT INTO catalogue_project_workers (session_id, project_id, ticket_id, assignment_seq)
VALUES (?, ?, ?, ?);

-- name: ProjectWorkerSessions :many
SELECT session_id FROM catalogue_project_workers WHERE project_id = ?
ORDER BY session_id;

-- name: ProjectStandingOfSession :many
SELECT CAST('router' AS TEXT) AS role, project_id, CAST('' AS TEXT) AS ticket_id,
       CAST(0 AS INTEGER) AS assignment_seq
FROM catalogue_projects WHERE router_session = @session_id
UNION ALL
SELECT CAST('worker' AS TEXT) AS role, project_id, ticket_id, assignment_seq
FROM catalogue_project_workers WHERE catalogue_project_workers.session_id = @session_id
UNION ALL
SELECT CAST('member' AS TEXT) AS role, project_id, CAST('' AS TEXT) AS ticket_id,
       CAST(0 AS INTEGER) AS assignment_seq
FROM catalogue_project_sessions WHERE catalogue_project_sessions.session_id = @session_id;

-- name: ProjectDetails :many
SELECT name, description, instructions, routing_note, revision
FROM catalogue_project_details WHERE project_id = ?;

-- name: SetProjectDetails :exec
INSERT INTO catalogue_project_details (project_id, name, description, instructions, routing_note, revision)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(project_id) DO UPDATE SET
  name = excluded.name,
  description = excluded.description,
  instructions = excluded.instructions,
  routing_note = excluded.routing_note,
  revision = excluded.revision;

-- name: ProjectMembers :many
SELECT session_id, added_ms
FROM catalogue_project_sessions WHERE project_id = ?
ORDER BY added_ms DESC, session_id DESC;

-- name: InsertProjectMember :exec
INSERT INTO catalogue_project_sessions (session_id, project_id, added_ms)
VALUES (?, ?, ?);

-- name: DeleteProjectMember :exec
DELETE FROM catalogue_project_sessions WHERE session_id = ?;

-- name: SessionAgencyLimits :many
SELECT fan_out, session_strands, depth_mode, depth_cap
FROM catalogue_session_agency WHERE session_id = ?;

-- name: SetSessionAgencyLimits :exec
INSERT INTO catalogue_session_agency (session_id, fan_out, session_strands, depth_mode, depth_cap)
VALUES (?, ?, ?, ?, ?)
ON CONFLICT(session_id) DO UPDATE SET
  fan_out = excluded.fan_out,
  session_strands = excluded.session_strands,
  depth_mode = excluded.depth_mode,
  depth_cap = excluded.depth_cap;

-- name: DeleteSessionAgencyLimits :exec
DELETE FROM catalogue_session_agency WHERE session_id = ?;

-- name: SessionWorktreeBase :many
SELECT base FROM catalogue_session_worktrees WHERE session_id = ?;

-- name: SetSessionWorktreeBase :exec
INSERT INTO catalogue_session_worktrees (session_id, base)
VALUES (?, ?)
ON CONFLICT(session_id) DO UPDATE SET base = excluded.base;

-- name: DeleteSessionWorktreeBase :exec
DELETE FROM catalogue_session_worktrees WHERE session_id = ?;

-- name: SessionAttention :many
SELECT pending_approvals, open_asks, open_finds, oldest_open_at, updated_at
FROM catalogue_session_attention WHERE session_id = ?;

-- name: SetSessionAttention :exec
INSERT INTO catalogue_session_attention (session_id, pending_approvals, open_asks, open_finds, oldest_open_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(session_id) DO UPDATE SET
  pending_approvals = excluded.pending_approvals,
  open_asks = excluded.open_asks,
  open_finds = excluded.open_finds,
  oldest_open_at = excluded.oldest_open_at,
  updated_at = excluded.updated_at;

-- name: DeleteSessionAttention :exec
DELETE FROM catalogue_session_attention WHERE session_id = ?;

-- name: SetInsightCopy :many
INSERT INTO catalogue_insight_copies (session_id, generation, lineage, revision, status, covers_entry, covers_seq, covers_at, brief_no, newer_records, records_at, model, written_at, cards, view)
VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(session_id) DO UPDATE SET
  generation = excluded.generation,
  lineage = excluded.lineage,
  revision = catalogue_insight_copies.revision + 1,
  status = excluded.status,
  covers_entry = excluded.covers_entry,
  covers_seq = excluded.covers_seq,
  covers_at = excluded.covers_at,
  brief_no = excluded.brief_no,
  newer_records = excluded.newer_records,
  records_at = excluded.records_at,
  model = excluded.model,
  written_at = excluded.written_at,
  cards = excluded.cards,
  view = excluded.view
WHERE (excluded.generation, excluded.lineage) >= (catalogue_insight_copies.generation, catalogue_insight_copies.lineage)
RETURNING revision;

-- name: InsightCopyColumns :many
SELECT generation, lineage, revision, nonce, status, covers_entry, covers_seq, covers_at, brief_no, newer_records, records_at, model, written_at
FROM catalogue_insight_copies WHERE session_id = ?;

-- name: InsightCopyCards :many
SELECT cards FROM catalogue_insight_copies WHERE session_id = ?;

-- name: InsightCopyPress :many
SELECT generation, lineage, revision, nonce, covers_seq, covers_at, brief_no
FROM catalogue_insight_copies WHERE session_id = ?;

-- name: InsightCopyView :many
SELECT view FROM catalogue_insight_copies WHERE session_id = ?;

-- name: InsightCaughtUpFor :many
SELECT generation, lineage, seq, brief, at, pressed_at
FROM catalogue_insight_caught_up WHERE session_id = ? AND principal_id = ?;

-- name: SetInsightCaughtUp :many
INSERT INTO catalogue_insight_caught_up (session_id, principal_id, generation, lineage, seq, brief, at, pressed_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(session_id, principal_id) DO UPDATE SET
  generation = excluded.generation,
  lineage = excluded.lineage,
  seq = excluded.seq,
  brief = excluded.brief,
  at = excluded.at,
  pressed_at = excluded.pressed_at
WHERE (excluded.generation, excluded.lineage) > (catalogue_insight_caught_up.generation, catalogue_insight_caught_up.lineage)
   OR ((excluded.generation, excluded.lineage) = (catalogue_insight_caught_up.generation, catalogue_insight_caught_up.lineage)
       AND excluded.seq >= catalogue_insight_caught_up.seq
       AND excluded.brief >= catalogue_insight_caught_up.brief
       AND (excluded.seq > catalogue_insight_caught_up.seq OR excluded.brief > catalogue_insight_caught_up.brief))
RETURNING seq;

-- name: InsightMarksFor :many
SELECT card_id, generation, mark, marked_at
FROM catalogue_insight_marks WHERE session_id = ? AND principal_id = ?
ORDER BY card_id LIMIT ?;

-- name: InsightMarkCount :many
SELECT COUNT(*) FROM catalogue_insight_marks WHERE session_id = ? AND principal_id = ?;

-- name: InsightOldestMark :many
SELECT card_id FROM catalogue_insight_marks WHERE session_id = ? AND principal_id = ?
ORDER BY marked_at, card_id LIMIT 1;

-- name: SetInsightMark :exec
INSERT INTO catalogue_insight_marks (session_id, principal_id, card_id, generation, mark, marked_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(session_id, principal_id, card_id) DO UPDATE SET
  generation = excluded.generation,
  mark = excluded.mark,
  marked_at = excluded.marked_at;

-- name: DeleteInsightMark :exec
DELETE FROM catalogue_insight_marks WHERE session_id = ? AND principal_id = ? AND card_id = ?;

-- name: DeleteInsightMarks :exec
DELETE FROM catalogue_insight_marks WHERE session_id = ?;

-- name: DeleteInsightCaughtUp :exec
DELETE FROM catalogue_insight_caught_up WHERE session_id = ?;

-- name: DeleteInsightCopy :exec
DELETE FROM catalogue_insight_copies WHERE session_id = ?;

-- name: InsightMarkOf :many
SELECT mark FROM catalogue_insight_marks WHERE session_id = ? AND principal_id = ? AND card_id = ?;
