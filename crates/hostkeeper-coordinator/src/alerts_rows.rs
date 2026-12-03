//! The book of alerts over a database's rows (`docs/design/coordinator-multi-instance.md`,
//! section 9, job `alerts`): an observation notes what it found in `alerts`, and an alert is
//! logged by the coordinator whose insert made its row, once however many coordinators observe
//! it. When the rows cannot be written the book falls back to its memory, so an alert is still
//! logged while the database is away (the alert that says so first of all).
//!
//! Only the alerts of the kinds [`super::Kind::noted_in_rows`] says are in the rows: the rows' key has no
//! finding, and a coordinator of the release before deletes the rows of the kinds it does not
//! derive. The other alerts (host health's) take the book's memory path, whatever the rows are:
//! their first second is the one the book's memory holds, and the coordinator that first observes
//! one logs it.

use std::sync::PoisonError;

use super::{Alert, Book, Observed, log};
use crate::store::postgres::alert_rows::{Key, PgAlerts};

impl Book {
    /// The same book noting its alerts in `rows`.
    #[must_use]
    pub(crate) fn over(mut self, rows: PgAlerts) -> Self {
        self.rows = Some(rows);
        self
    }

    /// The alerts `find` finds, for a list: over rows, each of the kinds the rows hold with the
    /// first observed second its row holds (now for one with no row yet), each of the others with
    /// the second the book's memory holds (now for one it does not hold), nothing written or
    /// logged; without rows, or when they cannot be read, an observation
    /// ([`Book::observe_with`]).
    pub(super) fn list_with<E>(
        &self,
        find: impl FnOnce() -> Result<(Vec<Alert>, u64), E>,
    ) -> Result<Vec<Observed>, E> {
        let Some(rows) = &self.rows else {
            return self.observe_with(find);
        };
        let (alerts, unix) = find()?;
        match rows.firsts(rowed_keys(&alerts)) {
            Ok(firsts) => {
                let mut firsts = firsts.into_iter();
                let seen = self.seen.lock().unwrap_or_else(PoisonError::into_inner);
                let listed: Vec<Observed> = alerts
                    .into_iter()
                    .map(|alert| {
                        let first = if alert.subject.kind.noted_in_rows() {
                            firsts.next().flatten()
                        } else {
                            seen.get(&alert.subject).copied()
                        };
                        Observed {
                            alert,
                            first_unix: first.unwrap_or(unix),
                        }
                    })
                    .collect();
                Ok(listed)
            }
            Err(why) => {
                tracing::warn!(%why, "the alert rows could not be read: the alerts are observed by this coordinator");
                self.observe_with(|| Ok((alerts, unix)))
            }
        }
    }
}

/// The key of `alert`'s subject in the rows.
pub(super) fn key(alert: &Alert) -> Key {
    let subject = &alert.subject;
    [
        subject.kind.log_token().to_owned(),
        if subject.group.is_empty() {
            subject.service.clone()
        } else {
            subject.group.clone()
        },
        subject.host.clone(),
        subject.version.clone(),
        subject.request.clone(),
        subject.other_host.clone(),
    ]
}

/// The keys of the alerts of `alerts` the rows hold ([`super::Kind::noted_in_rows`]), in their order: the
/// only alerts that reach the rows.
pub(super) fn rowed_keys(alerts: &[Alert]) -> Vec<Key> {
    alerts
        .iter()
        .filter(|alert| alert.subject.kind.noted_in_rows())
        .map(key)
        .collect()
}

/// The observation at `unix` of the alerts of `alerts` that the rows hold, as `rows` note them,
/// each alert this coordinator made the row of logged, in their order; none without rows or when
/// they could not be written. The other alerts are not noted.
pub(super) fn observed(
    rows: Option<&PgAlerts>,
    alerts: &[Alert],
    unix: u64,
) -> Option<Vec<Observed>> {
    let noted = rows?.note(rowed_keys(alerts), unix);
    let noted = noted
        .inspect_err(|why| {
            tracing::warn!(%why, "the alert rows could not be written: the alerts are judged by this coordinator's memory");
        })
        .ok()?;
    Some(
        alerts
            .iter()
            .filter(|alert| alert.subject.kind.noted_in_rows())
            .zip(noted)
            .map(|(alert, (first_unix, made))| {
                if made {
                    log(alert);
                }
                Observed {
                    alert: alert.clone(),
                    first_unix,
                }
            })
            .collect(),
    )
}
