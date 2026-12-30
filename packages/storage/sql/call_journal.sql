-- The daemon's record of the tool calls its sessions make (protocol-change/164),
-- kept until the one member that may read it has read it. One SQLite file for the
-- daemon, never replicated. Times are Unix milliseconds read from the system
-- clock, never the monotonic clock.
--
-- call_journal is one row. feed is a random name the file was given when it was
-- made, so that a reader notices when it is made anew. last_seq is the number of
-- the newest record ever written, and it outlives the record. held_bytes is what
-- the records still here take up.
CREATE TABLE call_journal(
  slot INTEGER NOT NULL PRIMARY KEY CHECK(slot = 1),
  feed TEXT NOT NULL CHECK(length(CAST(feed AS BLOB)) BETWEEN 1 AND 64),
  last_seq INTEGER NOT NULL CHECK(last_seq >= 0),
  held_bytes INTEGER NOT NULL CHECK(held_bytes >= 0)
);

-- call_record is one event of one call. record is the daemon's own encoding, one
-- JSON document whose secrets were masked before it came here.
CREATE TABLE call_record(
  seq INTEGER NOT NULL PRIMARY KEY CHECK(seq >= 1),
  at_ms INTEGER NOT NULL CHECK(at_ms >= 0),
  size INTEGER NOT NULL CHECK(size >= 1),
  record TEXT NOT NULL
);
