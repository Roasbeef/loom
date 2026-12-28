-- name: ProjectFilesRevision :many
SELECT revision FROM file_revision WHERE slot = 1;

-- name: ProjectFilesTouch :exec
UPDATE file_revision SET revision = revision + 1 WHERE slot = 1;

-- name: ProjectFilesCurrent :many
SELECT file_version.id, file_version.name, file_version.digest, file_version.size,
  file_version.author, file_version.session, file_version.ticket, file_version.saved_ms,
  CAST(EXISTS (SELECT 1 FROM file_pin WHERE file_pin.name = file_version.name) AS INTEGER) AS pinned
FROM file_version WHERE file_version.ended_ms IS NULL AND file_version.name > ?
ORDER BY file_version.name LIMIT ?;

-- name: ProjectFilesVersions :many
SELECT id, digest, size, author, session, ticket, saved_ms, ended_ms
FROM file_version WHERE name = ? ORDER BY id DESC LIMIT ?;

-- name: ProjectFilesVersion :many
SELECT name, digest, size, author, session, ticket, saved_ms, ended_ms
FROM file_version WHERE id = ?;

-- name: ProjectFilesDigestSize :many
SELECT size FROM file_version WHERE digest = ? LIMIT 1;

-- name: ProjectFilesUsed :many
SELECT CAST(COALESCE(SUM(size), 0) AS INTEGER) AS used
FROM (SELECT size FROM file_version GROUP BY digest);

-- name: ProjectFilesUsedNow :many
SELECT CAST(COALESCE(SUM(size), 0) AS INTEGER) AS used
FROM (SELECT size FROM file_version WHERE ended_ms IS NULL GROUP BY digest);

-- name: ProjectFilesCount :many
SELECT COUNT(*) AS versions, CAST(COALESCE(SUM(ended_ms IS NULL), 0) AS INTEGER) AS files
FROM file_version;

-- name: ProjectFilesInsert :one
INSERT INTO file_version (name, digest, size, author, session, ticket, saved_ms, ended_ms)
VALUES (?, ?, ?, ?, ?, ?, ?, NULL) RETURNING id;

-- name: ProjectFilesEnd :many
UPDATE file_version SET ended_ms = ? WHERE name = ? AND ended_ms IS NULL RETURNING id;

-- name: ProjectFilesPin :exec
INSERT INTO file_pin (name) VALUES (?) ON CONFLICT(name) DO NOTHING;

-- name: ProjectFilesUnpin :exec
DELETE FROM file_pin WHERE name = ?;

-- name: ProjectFilesPinned :many
SELECT name FROM file_pin ORDER BY name LIMIT ?;

-- name: ProjectFilesForget :many
DELETE FROM file_version WHERE ended_ms IS NOT NULL AND ended_ms <= ? RETURNING digest;

-- name: ProjectFilesDigests :many
SELECT DISTINCT digest FROM file_version;
