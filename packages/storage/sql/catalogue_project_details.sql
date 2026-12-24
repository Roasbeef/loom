-- Catalogue v26: what makes a project a place to work (protocol-change/138).
-- catalogue_project_details holds the owner's words about a project. The row
-- exists only once something was said, so a project made before this version
-- has none and reads as unnamed at revision 0. revision counts the changes,
-- and a write echoes the one it read. The byte bounds are repeated by the
-- decoder in storage/catalogue, which refuses a row outside them.
CREATE TABLE catalogue_project_details(
  project_id TEXT NOT NULL PRIMARY KEY REFERENCES catalogue_projects(project_id),
  name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 256),
  description TEXT NOT NULL CHECK(length(CAST(description AS BLOB)) <= 2048),
  instructions TEXT NOT NULL CHECK(length(CAST(instructions AS BLOB)) <= 16384),
  revision INTEGER NOT NULL CHECK(revision >= 1)
);

-- One row per ordinary session the owner put in a project. The primary key is
-- the session, so a session is a member of at most one project. A router or a
-- worker is never a member: its place is in the two tables of version 20.
CREATE TABLE catalogue_project_sessions(
  session_id TEXT NOT NULL PRIMARY KEY REFERENCES catalogue_sessions(session_id),
  project_id TEXT NOT NULL REFERENCES catalogue_projects(project_id),
  added_ms INTEGER NOT NULL CHECK(added_ms >= 0)
);

CREATE INDEX catalogue_project_sessions_by_project
  ON catalogue_project_sessions(project_id, added_ms);
