//! The records the coordinator writes to a host's log itself: the ids made by digest, the texts cut
//! to the bounds of a daemon's record, the stamp of the host, its serial and the time, a record
//! written twice, a host's whole log read newest first, and the errors of the log and of the
//! enrollment store. Each coordinator reads a time the test sets; none reads a clock.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use hostkeeper_wire::HostId;

use super::{CODE_ALERT_RAISED, MAX_HOST_RECORDS, SOURCE_COORDINATOR, cut, digest_id};
use crate::audit_file::UnixClock;
use crate::hardware_log::{HardwareLog, MemoryLog, Query, Record};
use crate::service::Coordinator;
use crate::testutil::{Rig, ops_of};

/// The time the coordinators of these tests read to begin with.
pub(crate) const NOW: u64 = 1_800_000_000;

/// The host `name`.
pub(crate) fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// A coordinator on a directory of its own, keeping its hardware event log in `log` and reading
/// the unix time `unix` holds. The rig stays alive as long as the test uses the coordinator.
pub(crate) fn coordinator(
    name: &str,
    log: Arc<dyn HardwareLog>,
    unix: &Arc<AtomicU64>,
) -> (Rig, Coordinator) {
    let rig = Rig::new(name);
    let held = Arc::clone(unix);
    let read: UnixClock = Arc::new(move || held.load(Ordering::SeqCst));
    let coordinator = Rig::start(&rig.dir, &rig.clock)
        .with_ops(ops_of(&rig.dir).with_unix(read))
        .with_hardware_log(log);
    (rig, coordinator)
}

/// A log in memory whose reads and writes fail while a test says so.
#[derive(Debug, Default)]
pub(crate) struct Faulty {
    log: MemoryLog,
    reads: AtomicBool,
    writes: AtomicBool,
}

impl Faulty {
    /// Makes every read fail, or work again.
    pub(crate) fn fail_reads(&self, on: bool) {
        self.reads.store(on, Ordering::SeqCst);
    }

    /// Makes every write fail, or work again.
    pub(crate) fn fail_writes(&self, on: bool) {
        self.writes.store(on, Ordering::SeqCst);
    }
}

impl HardwareLog for Faulty {
    fn write(&self, records: &[Record]) -> Result<(), String> {
        if self.writes.load(Ordering::SeqCst) {
            return Err("the log refused the write".to_owned());
        }
        self.log.write(records)
    }

    fn page(&self, query: &Query) -> Result<Vec<Record>, String> {
        if self.reads.load(Ordering::SeqCst) {
            return Err("the log refused the read".to_owned());
        }
        self.log.page(query)
    }
}

/// A record of the coordinator's with `event_id` at `time_unix`, the rest of it not stamped.
fn record(event_id: &str, time_unix: u64) -> Record {
    Record {
        event_id: event_id.to_owned(),
        time_unix,
        component: "host".to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: SOURCE_COORDINATOR.to_owned(),
        code: CODE_ALERT_RAISED.to_owned(),
        message: format!("{event_id} happened"),
        ..Record::default()
    }
}

/// Proves: an id is its prefix, a colon and 32 lower-case hex digits (the first 16 bytes of the
/// SHA-256 of the parts joined by NUL, pinned here by a known digest), at most 64 bytes for a
/// prefix of 31; the same parts make the same id, and parts that differ, in order or in where one
/// ends, make another.
///
/// Catches: an id that is not deterministic (two coordinators would write one record twice), one
/// longer than the log's key allows, and `ab` and `a`, `b` made one.
#[test]
fn an_id_is_a_prefix_and_a_digest_the_same_parts_always_make() {
    assert_eq!(
        digest_id("alert_raised", &["a", "b"]),
        "alert_raised:59b271ae1bbcb1d31d41929817f4b16f"
    );
    assert_eq!(
        digest_id("note", &["alpha"]),
        "note:8ed3f6ad685b959ead7022518e1af76c"
    );
    assert_eq!(
        digest_id("note", &[]),
        "note:e3b0c44298fc1c149afbf4c8996fb924"
    );
    let longest = digest_id(&"p".repeat(31), &["x"]);
    assert_eq!(longest.len(), 64);
    assert_eq!(digest_id("n", &["a", "b"]), digest_id("n", &["a", "b"]));
    assert_ne!(digest_id("n", &["a", "b"]), digest_id("n", &["b", "a"]));
    assert_ne!(digest_id("n", &["a", "b"]), digest_id("n", &["ab"]));
    assert_ne!(digest_id("n", &["a", "b"]), digest_id("m", &["a", "b"]));
}

/// Proves: a text is cut to at most the bytes asked for, at the last character boundary at or
/// before them: whole when it fits, and never inside a two-byte character.
///
/// Catches: a cut that splits a character (a panic, or a text that is not UTF-8) and one that
/// cuts a text that already fits.
#[test]
fn a_cut_text_ends_at_a_character_boundary() {
    assert_eq!(cut("abc", 10), "abc");
    assert_eq!(cut("abc", 3), "abc");
    assert_eq!(cut("abc", 2), "ab");
    assert_eq!(cut("aéb", 2), "a");
    assert_eq!(cut("aéb", 3), "aé");
    assert_eq!(cut("é", 0), "");
}

/// Proves: a record the coordinator writes is stamped with the host it is written for (whatever
/// host it named), the machine's serial (empty for a host no inventory record matches) and the
/// time now, and its message is cut to 120 bytes, its raw to 256 and its subject to 32, each at a
/// character boundary; the fields the caller set are kept.
///
/// Catches: a record that keeps another host's id, the time of the caller's own clock, or a text
/// over the bound a daemon's record keeps, and a cut inside a character.
#[test]
fn an_own_record_is_stamped_and_its_texts_are_cut() {
    let unix = Arc::new(AtomicU64::new(NOW + 7));
    let log = Arc::new(MemoryLog::default());
    let (_rig, coordinator) = coordinator("log-records-stamp", log.clone(), &unix);
    let sent = Record {
        host_id: "another".to_owned(),
        machine_serial: "SN-forged".to_owned(),
        observed_unix: 5,
        message: format!("a{}", "é".repeat(100)),
        raw: "r".repeat(300),
        subject: "é".repeat(20),
        about: "sel:1".to_owned(),
        ..record("own:1", NOW)
    };
    coordinator
        .write_own_records(&host("d1"), vec![sent])
        .expect("written");
    let held = coordinator.host_records(&host("d1")).expect("read");
    let [one] = held.as_slice() else {
        panic!("one record: {held:?}");
    };
    assert_eq!(
        (
            one.host_id.as_str(),
            one.machine_serial.as_str(),
            one.observed_unix,
            one.time_unix,
            one.event_id.as_str(),
            one.about.as_str(),
        ),
        ("d1", "", NOW + 7, NOW, "own:1", "sel:1")
    );
    assert_eq!(one.message.len(), 119);
    assert_eq!(one.message, format!("a{}", "é".repeat(59)));
    assert_eq!(one.raw, "r".repeat(256));
    assert_eq!(one.subject, "é".repeat(16));
    assert_eq!(
        log.page(&Query {
            host_id: Some("another".to_owned()),
            limit: 10,
            ..Query::default()
        })
        .expect("read"),
        Vec::new()
    );
}

/// Proves: a record the log holds already (the same host and `event_id`) is left as it was
/// written, with its first message and first observed time, and writing nothing at all writes
/// nothing and does not touch the log.
///
/// Catches: a repeat that replaces the first record or moves its observed time, and an empty
/// write that fails on a log that is down.
#[test]
fn a_record_written_again_is_left_as_it_is_and_none_writes_nothing() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("log-records-again", log.clone(), &unix);
    coordinator
        .write_own_records(&host("d1"), vec![record("own:1", NOW)])
        .expect("written");
    unix.store(NOW + 60, Ordering::SeqCst);
    let again = Record {
        message: "a second wording".to_owned(),
        ..record("own:1", NOW + 60)
    };
    coordinator
        .write_own_records(&host("d1"), vec![again])
        .expect("written again");
    let held = coordinator.host_records(&host("d1")).expect("read");
    assert_eq!(held.len(), 1);
    assert_eq!(
        (
            held[0].message.as_str(),
            held[0].observed_unix,
            held[0].time_unix
        ),
        ("own:1 happened", NOW, NOW)
    );
    log.fail_writes(true);
    assert_eq!(
        coordinator.write_own_records(&host("d1"), Vec::new()),
        Ok(())
    );
}

/// Proves: a host's records are its whole log, newest first by the time the record says, and
/// those of another host are not among them; a host with none has none.
///
/// Catches: a read that lists every host's records, one that cuts the log short, and one in the
/// wrong order.
#[test]
fn a_hosts_records_are_its_log_newest_first() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator) =
        coordinator("log-records-host", Arc::new(MemoryLog::default()), &unix);
    coordinator
        .write_own_records(
            &host("d1"),
            vec![
                record("own:1", 100),
                record("own:3", 300),
                record("own:2", 200),
            ],
        )
        .expect("written");
    coordinator
        .write_own_records(&host("d2"), vec![record("own:9", 900)])
        .expect("written");
    let ids = |host_id: &str| -> Vec<String> {
        coordinator
            .host_records(&host(host_id))
            .expect("read")
            .into_iter()
            .map(|one| one.event_id)
            .collect()
    };
    assert_eq!(ids("d1"), ["own:3", "own:2", "own:1"]);
    assert_eq!(ids("d2"), ["own:9"]);
    assert_eq!(ids("d3"), Vec::<String>::new());
    assert_eq!(MAX_HOST_RECORDS, 65_536);
}

/// Proves: a log that cannot be written or read answers the log's own error, and nothing is
/// written for the write that failed; once it works again the same write is made.
///
/// Catches: a failed write reported as written, a read that hides the log's error, and an error
/// that leaves the records half written.
#[test]
fn the_logs_errors_are_the_errors_of_the_calls() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("log-records-errors", log.clone(), &unix);
    log.fail_writes(true);
    assert_eq!(
        coordinator.write_own_records(&host("d1"), vec![record("own:1", NOW)]),
        Err("the log refused the write".to_owned())
    );
    log.fail_writes(false);
    assert_eq!(coordinator.host_records(&host("d1")), Ok(Vec::new()));
    log.fail_reads(true);
    assert_eq!(
        coordinator.host_records(&host("d1")),
        Err("the log refused the read".to_owned())
    );
    log.fail_reads(false);
    coordinator
        .write_own_records(&host("d1"), vec![record("own:1", NOW)])
        .expect("written");
    assert_eq!(
        coordinator.host_records(&host("d1")).expect("read").len(),
        1
    );
}

/// Proves: when the enrollment store cannot be read for the host's inventory record, the write
/// fails with the store's error and nothing is written.
///
/// Catches: a record written with a serial that was never read, and a store error swallowed.
#[test]
fn an_enrollment_store_that_cannot_be_read_writes_nothing() {
    use crate::enrollment::os_random;
    use crate::enrollment::tests::support::Rig as EnrollmentRig;
    let fs = Arc::new(hostkeeper_enrollment::fs::FaultFs::new());
    let enrollment = EnrollmentRig::over("log-records-fs", fs.clone(), os_random());
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator) = coordinator(
        "log-records-fs-coordinator",
        Arc::new(MemoryLog::default()),
        &unix,
    );
    let coordinator = coordinator.with_enrollment(Arc::clone(&enrollment.enrollment));
    fs.fail_at(fs.count() + 1);
    let written = coordinator.write_own_records(&host("d1"), vec![record("own:1", NOW)]);
    assert!(written.is_err(), "{written:?}");
    assert_eq!(coordinator.host_records(&host("d1")), Ok(Vec::new()));
}
