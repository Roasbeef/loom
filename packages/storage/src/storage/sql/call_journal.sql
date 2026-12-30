-- name: CallJournalBegin :exec
INSERT INTO call_journal (slot, feed, last_seq, held_bytes) VALUES (1, ?, 0, 0);

-- name: CallJournalHead :many
SELECT feed, last_seq, held_bytes FROM call_journal WHERE slot = 1;

-- name: CallJournalAdvance :exec
UPDATE call_journal SET last_seq = ?, held_bytes = ? WHERE slot = 1;

-- name: CallJournalInsert :exec
INSERT INTO call_record (seq, at_ms, size, record) VALUES (?, ?, ?, ?);

-- name: CallJournalAfter :many
SELECT seq, at_ms, size, record FROM call_record WHERE seq > ? ORDER BY seq LIMIT ?;

-- name: CallJournalOldest :many
SELECT seq, size FROM call_record ORDER BY seq LIMIT ?;

-- name: CallJournalForget :many
DELETE FROM call_record WHERE seq <= ? RETURNING size;
