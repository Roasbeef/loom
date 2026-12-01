-- Catalogue v25: the saved copy of a session's insights, each reader's place,
-- and each reader's marks on lines (protocol-change/135).
CREATE TABLE catalogue_insight_copies(
  session_id TEXT NOT NULL PRIMARY KEY REFERENCES catalogue_sessions(session_id),
  generation INTEGER NOT NULL CHECK(generation >= 0 AND generation <= 2147483647),
  lineage INTEGER NOT NULL CHECK(lineage >= 0 AND lineage <= 2147483647),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  -- Made once, when the row is inserted, and never changed by an update. A row
  -- that is removed and written again gets a new one, so a view token that
  -- includes it never names two different copies.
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
  -- A table constraint must follow every column definition in SQLite, so the
  -- covers_* group check sits here and not beside the columns it constrains.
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
