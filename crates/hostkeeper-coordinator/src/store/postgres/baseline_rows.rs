//! The hosts' capacity baselines as rows of `host_baselines` (migration `0034`;
//! `docs/design/host-health-alerts.md`, sections 4.3 and 9): one row per host, keyed by the host
//! (compared byte by byte, `COLLATE "C"`), holding the host's [`HostBaseline`] as one JSON
//! document. A write is an upsert on the host in one transaction, so the row holds the last
//! baseline written, whichever coordinator wrote it; a read is made on the read-only session. A
//! row whose document is not a baseline fails the read of it, naming the host.

use std::collections::BTreeMap;

use super::Postgres;
use crate::baseline::{BaselineStore, HostBaseline};

/// The baselines of a coordinator over a database.
#[derive(Clone)]
pub(crate) struct PgBaselines {
    store: Postgres,
}

impl std::fmt::Debug for PgBaselines {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PgBaselines").finish_non_exhaustive()
    }
}

impl PgBaselines {
    /// The baselines of `store`.
    pub(crate) fn new(store: Postgres) -> PgBaselines {
        PgBaselines { store }
    }
}

/// The baseline `doc` holds, as the row of `host` read it.
fn baseline_of(host: &str, doc: &str) -> Result<HostBaseline, String> {
    serde_json::from_str(doc)
        .map_err(|why| format!("the baseline of {host} in the database is not a baseline: {why}"))
}

impl BaselineStore for PgBaselines {
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String> {
        let key = host.to_owned();
        let doc: Option<String> = self.store.read(move |session| {
            Ok(session
                .query_opt("SELECT doc FROM host_baselines WHERE host_id = $1", &[&key])?
                .map(|row| row.get(0)))
        })?;
        doc.map(|doc| baseline_of(host, &doc)).transpose()
    }

    fn all(&self) -> Result<BTreeMap<String, HostBaseline>, String> {
        let rows: Vec<(String, String)> = self.store.read(|session| {
            Ok(session
                .query("SELECT host_id, doc FROM host_baselines", &[])?
                .iter()
                .map(|row| (row.get(0), row.get(1)))
                .collect())
        })?;
        rows.into_iter()
            .map(|(host, doc)| baseline_of(&host, &doc).map(|baseline| (host, baseline)))
            .collect()
    }

    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String> {
        let key = host.to_owned();
        let doc = serde_json::json!(baseline).to_string();
        self.store
            .write(move |tx| {
                tx.execute(
                    "INSERT INTO host_baselines (host_id, doc) VALUES ($1, $2) \
                     ON CONFLICT (host_id) DO UPDATE SET doc = excluded.doc",
                    &[&key, &doc],
                )?;
                Ok(())
            })
            .map_err(|fail| fail.why().to_owned())
    }
}
