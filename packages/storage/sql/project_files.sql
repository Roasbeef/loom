-- A project's shared files (protocol-change/150). One SQLite file per project,
-- beside the directory that holds the contents, and never replicated. The file
-- is its own database and holds no catalogue table. Times are Unix milliseconds
-- read from the system clock, never the monotonic clock.
--
-- file_version is one row for each contents a name has ever stood for and that
-- is still kept. digest and size describe the contents, which live outside the
-- database under their digest. author says in what part the contents were saved:
-- owner, router, worker or member. session and ticket name the session that
-- saved them and the ticket it worked, and are empty for the owner. ended_ms is
-- NULL for the contents the name stands for now, and otherwise the time they
-- were replaced or removed, from which the retention counts.
CREATE TABLE file_version(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 256),
  digest TEXT NOT NULL CHECK(length(digest) = 64),
  size INTEGER NOT NULL CHECK(size >= 0),
  author TEXT NOT NULL CHECK(author IN ('owner', 'router', 'worker', 'member')),
  session TEXT NOT NULL CHECK(length(CAST(session AS BLOB)) <= 64),
  ticket TEXT NOT NULL CHECK(length(CAST(ticket AS BLOB)) <= 128),
  saved_ms INTEGER NOT NULL CHECK(saved_ms >= 0),
  ended_ms INTEGER CHECK(ended_ms >= 0)
);

-- A name stands for at most one contents at a time.
CREATE UNIQUE INDEX file_version_current ON file_version(name) WHERE ended_ms IS NULL;
CREATE INDEX file_version_name ON file_version(name, id);
CREATE INDEX file_version_digest ON file_version(digest);
CREATE INDEX file_version_ended ON file_version(ended_ms) WHERE ended_ms IS NOT NULL;

-- The names the owner pinned. A pin belongs to the name and not to a version,
-- so replacing a file keeps it, and removing the file drops it.
CREATE TABLE file_pin(
  name TEXT NOT NULL PRIMARY KEY CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 256)
);

-- One number that rises with every change, which a client compares to know
-- whether the list it holds is the one in force.
CREATE TABLE file_revision(
  slot INTEGER NOT NULL PRIMARY KEY CHECK(slot = 1),
  revision INTEGER NOT NULL CHECK(revision >= 0)
);

INSERT INTO file_revision (slot, revision) VALUES (1, 0);
