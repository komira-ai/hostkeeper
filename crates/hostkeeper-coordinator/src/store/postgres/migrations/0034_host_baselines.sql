-- older-releases: may-run
-- Each host's capacity baseline (docs/design/host-health-alerts.md, sections 4.3 and 9): one row
-- per host, keyed by the host, holding the baseline as one JSON document in `doc` (what the
-- inventory gave for the host's installed memory, the high-water marks of its capacity, the last
-- report judged, and the capacity findings still open). The document has its own additive form
-- (every field optional), so a later release adds a field without a migration. Unlike the hardware
-- event log, a row is replaced by each change of the baseline (an upsert on the host).
--
-- A release before has no such table and never reads it; it runs on a database that holds it and
-- leaves its rows as they are.
-- A shipped migration is never edited: its SHA-256 is pinned by a test.
CREATE TABLE host_baselines (
  host_id text COLLATE "C" PRIMARY KEY,
  doc     text NOT NULL
);
