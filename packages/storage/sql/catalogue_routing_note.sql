-- Catalogue v27: what belongs in a project, in the owner's words
-- (protocol-change/139). The note is read when a message is routed, and with
-- `[project] router = "jev"` it is sent with the message to the decision
-- service. A project described before this version has said nothing.
ALTER TABLE catalogue_project_details ADD COLUMN routing_note TEXT NOT NULL
  DEFAULT '' CHECK(length(CAST(routing_note AS BLOB)) <= 500);
