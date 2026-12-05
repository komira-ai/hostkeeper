//! The records the coordinator writes to a host's hardware event log itself
//! (`docs/design/host-health-alerts.md`, sections 2.1 and 5.2), as opposed to the ones a daemon
//! reports ([`crate::hardware_log::Record::of`]): an alert's raising and clearing (source
//! `coordinator`, [`crate::alerts`]), a capacity found short (source `baseline`,
//! `crate::baseline`), a reboot with no clean shutdown (source `shutdown`) and an operator's note
//! (source `operator`, `crate::alerts_notes`).
//!
//! The ids of these records are made by [`digest_id`] from what the record is about, so two
//! coordinators that write the same record make the same id, and the log's conditional insert
//! keeps one. [`Coordinator::write_own_records`] stamps them with the host, its machine's serial
//! and the time now, and cuts each text to the bound a daemon's record keeps.
//! [`Coordinator::host_records`] reads a host's whole log back.

use hostkeeper_proto::health::{MAX_MESSAGE, MAX_RAW, MAX_SUBJECT};
use hostkeeper_wire::HostId;
use sha2::{Digest, Sha256};

use crate::hardware_log::{Query, Record};
use crate::service::Coordinator;

/// The source of an `alert_raised` and an `alert_cleared` record.
pub(crate) const SOURCE_COORDINATOR: &str = "coordinator";
/// The source of a `capacity_short` record.
pub(crate) const SOURCE_BASELINE: &str = "baseline";
/// The source of an `unexpected_reboot` record of a Linux host, from the heartbeat's marker of a
/// clean shutdown.
pub(crate) const SOURCE_SHUTDOWN: &str = "shutdown";
/// The source of an operator's note.
pub(crate) const SOURCE_OPERATOR: &str = "operator";

/// The code of the record that raises an alert.
pub(crate) const CODE_ALERT_RAISED: &str = "alert_raised";
/// The code of the record that ends an alert.
pub(crate) const CODE_ALERT_CLEARED: &str = "alert_cleared";
/// The code of an operator's note.
pub(crate) const CODE_NOTE: &str = "note";
/// The code of a capacity found short of its baseline.
pub(crate) const CODE_CAPACITY_SHORT: &str = "capacity_short";
/// The code of a reboot with no clean shutdown.
pub(crate) const CODE_UNEXPECTED_REBOOT: &str = "unexpected_reboot";
/// The code of a BMC that is absent or does not answer (a daemon's record).
pub(crate) const CODE_BMC_MISSING: &str = "bmc_missing";

/// The most records of one host the coordinator reads at once: its whole log, for every purpose
/// here.
pub(crate) const MAX_HOST_RECORDS: usize = 65_536;

/// How many bytes of a SHA-256 digest an id keeps: 16, so 32 hex digits.
const DIGEST_BYTES: usize = 16;

/// `prefix:` and the first 16 bytes of the SHA-256 of `parts` joined by NUL, in lower-case hex: at
/// most 64 bytes for a prefix of at most 31 bytes. Deterministic, so two coordinators make the
/// same id.
pub(crate) fn digest_id(prefix: &str, parts: &[&str]) -> String {
    let mut digest = Sha256::new();
    for (place, part) in parts.iter().enumerate() {
        if place > 0 {
            digest.update([0u8]);
        }
        digest.update(part.as_bytes());
    }
    let hash: [u8; 32] = digest.finalize().into();
    format!(
        "{prefix}:{}",
        crate::xcode_store::hex(&hash[..DIGEST_BYTES])
    )
}

/// `text` cut to at most `max` bytes at a char boundary.
pub(crate) fn cut(text: &str, max: usize) -> String {
    crate::repository_push::cut(text, max).to_owned()
}

impl Coordinator {
    /// Writes `records`, made by the coordinator, to `host`'s log: each gets host_id = `host`, the
    /// host's machine serial (as [`Self::write_hardware_events`] finds it; empty when none) and
    /// `observed_unix` = this coordinator's time now; its message is cut to 120 bytes, its raw to
    /// 256 and its subject to 32. A record already in the log (the same host and `event_id`) is
    /// left as it is.
    ///
    /// # Errors
    /// Why the host's serial could not be read or the log could not be written: none of the
    /// records is written.
    pub(crate) fn write_own_records(
        &self,
        host: &HostId,
        records: Vec<Record>,
    ) -> Result<(), String> {
        if records.is_empty() {
            return Ok(());
        }
        let serial = self.machine_serial(host).map_err(|why| why.to_string())?;
        let observed = self.ops.unix_now();
        let stamped: Vec<Record> = records
            .into_iter()
            .map(|record| Record {
                host_id: host.as_str().to_owned(),
                machine_serial: serial.clone(),
                observed_unix: observed,
                message: cut(&record.message, MAX_MESSAGE),
                raw: cut(&record.raw, MAX_RAW),
                subject: cut(&record.subject, MAX_SUBJECT),
                ..record
            })
            .collect();
        self.hardware.write(&stamped)
    }

    /// Every record of `host`'s log, newest first (at most [`MAX_HOST_RECORDS`]).
    ///
    /// # Errors
    /// Why the log could not be read.
    pub(crate) fn host_records(&self, host: &HostId) -> Result<Vec<Record>, String> {
        self.hardware.page(&Query {
            host_id: Some(host.as_str().to_owned()),
            limit: MAX_HOST_RECORDS,
            ..Query::default()
        })
    }
}

#[cfg(test)]
#[path = "log_records_tests.rs"]
pub(crate) mod tests;
