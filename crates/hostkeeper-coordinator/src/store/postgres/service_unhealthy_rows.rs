//! When the hosts' services became unhealthy, as rows of `service_unhealthy` (migration `0035`;
//! `docs/design/host-health-alerts.md`, sections 5.1 and 9): one row per host and service, keyed
//! by both (compared byte by byte, `COLLATE "C"`), holding the unix second. A beginning is a
//! conditional insert (`ON CONFLICT DO NOTHING`), so the first second any coordinator wrote stands;
//! an end deletes the row. A read is made on the read-only session. A second the table cannot hold
//! as a `bigint` (past `i64::MAX`) is refused by the write; a negative one read is refused, naming
//! the host and the service.

use std::collections::BTreeMap;

use super::Postgres;
use crate::service_health::{Since, UnhealthyStore};

/// The seconds of a coordinator over a database.
#[derive(Clone)]
pub(crate) struct PgUnhealthy {
    store: Postgres,
}

impl std::fmt::Debug for PgUnhealthy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PgUnhealthy").finish_non_exhaustive()
    }
}

impl PgUnhealthy {
    /// The seconds of `store`.
    pub(crate) fn new(store: Postgres) -> PgUnhealthy {
        PgUnhealthy { store }
    }
}

/// The second `since` of `service` of `host`, as the table held it.
fn second_of(host: &str, service: &str, since: i64) -> Result<u64, String> {
    u64::try_from(since).map_err(|_| {
        format!(
            "the second {service} of {host} became unhealthy is negative in the database: {since}"
        )
    })
}

impl UnhealthyStore for PgUnhealthy {
    fn of_host(&self, host: &str) -> Result<BTreeMap<String, u64>, String> {
        let key = host.to_owned();
        let rows: Vec<(String, i64)> = self.store.read(move |session| {
            Ok(session
                .query(
                    "SELECT service, since_unix FROM service_unhealthy WHERE host_id = $1",
                    &[&key],
                )?
                .iter()
                .map(|row| (row.get(0), row.get(1)))
                .collect())
        })?;
        rows.into_iter()
            .map(|(service, since)| second_of(host, &service, since).map(|at| (service, at)))
            .collect()
    }

    fn all(&self) -> Result<Since, String> {
        let rows: Vec<(String, String, i64)> = self.store.read(|session| {
            Ok(session
                .query(
                    "SELECT host_id, service, since_unix FROM service_unhealthy",
                    &[],
                )?
                .iter()
                .map(|row| (row.get(0), row.get(1), row.get(2)))
                .collect())
        })?;
        let mut all = Since::new();
        for (host, service, since) in rows {
            let at = second_of(&host, &service, since)?;
            all.entry(host).or_default().insert(service, at);
        }
        Ok(all)
    }

    fn begin(&self, host: &str, service: &str, since: u64) -> Result<(), String> {
        let since = i64::try_from(since)
            .map_err(|_| format!("the second {since} is past what the database holds"))?;
        let (host, service) = (host.to_owned(), service.to_owned());
        self.store
            .write(move |tx| {
                tx.execute(
                    "INSERT INTO service_unhealthy (host_id, service, since_unix) \
                     VALUES ($1, $2, $3) ON CONFLICT (host_id, service) DO NOTHING",
                    &[&host, &service, &since],
                )?;
                Ok(())
            })
            .map_err(|fail| fail.why().to_owned())
    }

    fn end(&self, host: &str, service: &str) -> Result<(), String> {
        let (host, service) = (host.to_owned(), service.to_owned());
        self.store
            .write(move |tx| {
                tx.execute(
                    "DELETE FROM service_unhealthy WHERE host_id = $1 AND service = $2",
                    &[&host, &service],
                )?;
                Ok(())
            })
            .map_err(|fail| fail.why().to_owned())
    }
}
