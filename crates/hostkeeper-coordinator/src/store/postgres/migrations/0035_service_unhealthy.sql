-- older-releases: may-run
-- When each managed service of each host became unhealthy (docs/design/host-health-alerts.md,
-- sections 5.1 and 9): one row per host and service, keyed by both (compared byte by byte,
-- `COLLATE "C"`), holding the unix second the coordinator that heard it first wrote. A row is
-- inserted when a heartbeat says the service is unhealthy and the table holds none for it (a
-- conditional insert: the first second written stands), and deleted when a heartbeat says it is
-- anything else, so every coordinator over the database, and a restarted one, counts the alert
-- `service_unhealthy` from the same second.
--
-- A release before has no such table and never reads it; it runs on a database that holds it and
-- leaves its rows as they are.
-- A shipped migration is never edited: its SHA-256 is pinned by a test.
CREATE TABLE service_unhealthy (
  host_id    text COLLATE "C" NOT NULL,
  service    text COLLATE "C" NOT NULL,
  since_unix bigint NOT NULL,
  PRIMARY KEY (host_id, service)
);
