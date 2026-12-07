//! The journal of the alerts of hosts: an `alert_raised` record when an alert of a host is first
//! observed and not again while it stands, an `alert_cleared` record and an info line when it ends,
//! a new episode when it comes back, and nothing when a log could not be read or written. The
//! alerts are given to the journal as an observation finds them; each coordinator reads a time the
//! test sets.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::{key_of, token_of};
use crate::alerts::log_alerts::HealthFacts;
use crate::alerts::{Alert, Kind, Observed, Said, Subject};
use crate::hardware_log::{HardwareLog, MemoryLog, Query, Record};
use crate::log_records::tests::{Faulty, NOW, coordinator, host};
use crate::log_records::{CODE_ALERT_CLEARED, CODE_ALERT_RAISED, digest_id};
use crate::service::Coordinator;
use crate::testutil::{Log, Rig, beat};

/// A halt of kbf that `host` reported, as an observation finds it, first observed at `first_unix`.
fn halt_of(host: &str, first_unix: u64) -> Observed {
    Observed {
        alert: Alert {
            subject: Subject {
                service: "kbf".to_owned(),
                host: host.to_owned(),
                version: "2.0".to_owned(),
                ..Subject::of(Kind::Halt)
            },
            message: "kbf is halted".to_owned(),
            said: Said::default(),
        },
        first_unix,
    }
}

/// A fault of `d1`'s memory, as the derivation from the log finds it, anchored at `sel:1`.
fn fault_of_d1(first_unix: u64, events: &[&str]) -> Observed {
    Observed {
        alert: Alert {
            subject: Subject {
                host: "d1".to_owned(),
                finding: "ecc/DIMM D1".to_owned(),
                ..Subject::of(Kind::HardwareFault)
            },
            message: "d1: Uncorrectable ECC error".to_owned(),
            said: Said {
                severity: Some(proto::AlertSeverity::Warning),
                events: events.iter().map(|id| (*id).to_owned()).collect(),
                component: "memory".to_owned(),
                ..Said::default()
            },
        },
        first_unix,
    }
}

/// The journal of `observed`, over the facts the coordinator reads now of the hosts `heard`.
fn journal(coordinator: &Coordinator, heard: &[&str], observed: &[Observed]) {
    let heard: Vec<HostId> = heard.iter().map(|name| host(name)).collect();
    coordinator.journal_alerts(observed, &coordinator.health_facts(&heard));
}

/// The records of `d1`'s log, oldest first.
fn records_of(coordinator: &Coordinator, name: &str) -> Vec<Record> {
    let mut records = coordinator.host_records(&host(name)).expect("read");
    records.reverse();
    records
}

/// A coordinator over a log in memory that reads the time `unix` holds.
fn over_memory(name: &str, unix: &Arc<AtomicU64>) -> (Rig, Coordinator, Arc<MemoryLog>) {
    let log = Arc::new(MemoryLog::default());
    let (rig, coordinator) = coordinator(name, log.clone(), unix);
    (rig, coordinator, log)
}

/// Proves: an alert that names a heard host is raised in its log once: a record of the
/// coordinator's, `alert_raised`, asserted, with the alert's severity, the component `host` for an
/// alert of no records, `<kind token>: <message>`, the line `alert <key>` that tells the alert,
/// the second it was first observed and the time now; a later observation of the same alert, even
/// with another first-observed time (another coordinator's), writes nothing.
///
/// Catches: an alert raised at every observation (the log would grow by one record every 15
/// seconds), one raised under a time that changes, and a record that does not say which alert it
/// raised.
#[test]
fn an_alert_of_a_host_is_raised_once_while_it_stands() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, _log) = over_memory("journal-raised", &unix);
    let halt = halt_of("d1", NOW - 50);
    journal(&coordinator, &["d1"], std::slice::from_ref(&halt));
    let key = key_of(&halt.alert);
    let raised = records_of(&coordinator, "d1");
    assert_eq!(
        raised,
        vec![Record {
            host_id: "d1".to_owned(),
            event_id: digest_id("alert_raised", &[&key, &(NOW - 50).to_string()]),
            time_unix: NOW - 50,
            observed_unix: NOW,
            component: "host".to_owned(),
            severity: "critical".to_owned(),
            state: "asserted".to_owned(),
            source: "coordinator".to_owned(),
            code: CODE_ALERT_RAISED.to_owned(),
            message: "halt: kbf is halted".to_owned(),
            raw: format!("alert {key}"),
            ..Record::default()
        }]
    );
    assert_eq!(raised[0].raw.len(), "alert ".len() + "key:".len() + 32);
    unix.store(NOW + 15, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[halt_of("d1", NOW - 35)]);
    journal(&coordinator, &["d1"], &[halt_of("d1", NOW + 15)]);
    assert_eq!(records_of(&coordinator, "d1"), raised);
}

/// Proves: the raising of an alert with records names their first as its episode, takes the
/// component and the severity the alert carries and the boot the host's last health says, and
/// cuts a long message to the 120 bytes of a record.
///
/// Catches: a hardware fault raised under the wrong component or at the kind's severity, an
/// episode that moves with the clock, a boot lost, and a message over the bound.
#[test]
fn the_raising_of_a_fault_says_its_component_severity_boot_and_first_record() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, _log) = over_memory("journal-fault", &unix);
    coordinator.health.reports.note(
        &host("d1"),
        agent::HostHealth {
            boot_id: "b7".to_owned(),
            ..agent::HostHealth::default()
        },
    );
    let mut fault = fault_of_d1(NOW - 5, &["sel:1", "sel:2"]);
    fault.alert.message = format!("d1: {}", "é".repeat(100));
    journal(&coordinator, &["d1"], std::slice::from_ref(&fault));
    let [raised] = records_of(&coordinator, "d1")
        .try_into()
        .expect("one record");
    let key = key_of(&fault.alert);
    assert_eq!(raised.event_id, digest_id("alert_raised", &[&key, "sel:1"]));
    assert_eq!(
        (
            raised.component.as_str(),
            raised.severity.as_str(),
            raised.boot_id.as_str(),
            raised.time_unix,
        ),
        ("memory", "warning", "b7", NOW - 5)
    );
    assert!(raised.message.starts_with("hardware_fault: d1: é"));
    assert!(raised.message.len() <= 120);
}

/// Proves: an alert that is no longer found ends in the log: an `alert_cleared` record about its
/// raising, deasserted, at info, with the time now and the same line, and one info line
/// `alert=cleared` naming the kind and the host; a later observation writes and logs nothing more.
///
/// Catches: an alert that never ends in the log, one that ends at every observation, and an end
/// that is not told in the coordinator's log.
#[test]
fn an_alert_that_ends_is_cleared_once_and_the_end_is_logged() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, _log) = over_memory("journal-cleared", &unix);
    let text = Log::default();
    let _guard = text.install();
    let halt = halt_of("d1", NOW);
    journal(&coordinator, &["d1"], std::slice::from_ref(&halt));
    let raised = records_of(&coordinator, "d1");
    unix.store(NOW + 60, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[]);
    let after = records_of(&coordinator, "d1");
    let [first, cleared] = after.as_slice() else {
        panic!("two records: {after:?}");
    };
    assert_eq!(first, &raised[0]);
    assert_eq!(
        cleared,
        &Record {
            host_id: "d1".to_owned(),
            event_id: digest_id("alert_cleared", &[&first.event_id]),
            time_unix: NOW + 60,
            observed_unix: NOW + 60,
            component: "host".to_owned(),
            severity: "info".to_owned(),
            state: "deasserted".to_owned(),
            source: "coordinator".to_owned(),
            code: CODE_ALERT_CLEARED.to_owned(),
            message: "halt: ended".to_owned(),
            raw: first.raw.clone(),
            about: first.event_id.clone(),
            ..Record::default()
        }
    );
    let lines: Vec<String> = text
        .text()
        .lines()
        .filter(|line| line.contains(r#"alert="cleared""#))
        .map(str::to_owned)
        .collect();
    let [line] = lines.as_slice() else {
        panic!("one line: {}", text.text());
    };
    assert!(line.contains(" INFO "), "{line}");
    assert!(line.contains("kind=halt host=d1"), "{line}");
    unix.store(NOW + 75, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[]);
    assert_eq!(records_of(&coordinator, "d1"), after);
    assert_eq!(text.text().matches(r#"alert="cleared""#).count(), 1);
}

/// Proves: an alert that ends and comes back is a new episode: its second raising is a record of
/// its own (under another first record, or another first-observed time), after the clearing of
/// the first, and the log lists raised, cleared, raised; the first raising stays ended.
///
/// Catches: a returning alert that stays unwritten because its first raising is in the log, and a
/// second episode that reuses the first one's id (the log would keep the first record and drop
/// the second).
#[test]
fn an_alert_that_comes_back_is_raised_again_as_a_new_episode() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, _log) = over_memory("journal-episodes", &unix);
    journal(&coordinator, &["d1"], &[fault_of_d1(NOW, &["sel:1"])]);
    unix.store(NOW + 30, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[]);
    unix.store(NOW + 60, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[fault_of_d1(NOW + 60, &["sel:2"])]);
    let records = records_of(&coordinator, "d1");
    assert_eq!(
        records
            .iter()
            .map(|record| record.code.as_str())
            .collect::<Vec<_>>(),
        [CODE_ALERT_RAISED, CODE_ALERT_CLEARED, CODE_ALERT_RAISED]
    );
    assert_ne!(records[0].event_id, records[2].event_id);
    assert_eq!(records[0].raw, records[2].raw);
    assert_eq!(records[1].about, records[0].event_id);
    unix.store(NOW + 90, Ordering::SeqCst);
    journal(&coordinator, &["d1"], &[fault_of_d1(NOW + 60, &["sel:2"])]);
    assert_eq!(records_of(&coordinator, "d1"), records);
}

/// Proves: two alerts of one host are two raisings, each cleared when its own alert ends, and the
/// alert of another host is journaled in that host's log alone.
///
/// Catches: two findings of one kind sharing a raising, and one alert's end clearing another's.
#[test]
fn each_alert_has_its_own_raising_and_its_own_end() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, _log) = over_memory("journal-two", &unix);
    let first = fault_of_d1(NOW, &["sel:1"]);
    let mut second = fault_of_d1(NOW, &["sel:2"]);
    second.alert.subject.finding = "ecc/DIMM D2".to_owned();
    let other = halt_of("d2", NOW);
    journal(
        &coordinator,
        &["d1", "d2"],
        &[first.clone(), second.clone(), other.clone()],
    );
    assert_eq!(records_of(&coordinator, "d1").len(), 2);
    assert_eq!(records_of(&coordinator, "d2").len(), 1);
    unix.store(NOW + 15, Ordering::SeqCst);
    journal(&coordinator, &["d1", "d2"], &[second, other]);
    let d1 = records_of(&coordinator, "d1");
    assert_eq!(d1.len(), 3);
    let cleared = &d1[2];
    assert_eq!(cleared.code, CODE_ALERT_CLEARED);
    assert_eq!(cleared.raw, format!("alert {}", key_of(&first.alert)));
    assert_eq!(records_of(&coordinator, "d2").len(), 1);
}

/// Proves: an alert that names no host, or a name that is no host id, is journaled nowhere.
///
/// Catches: a halt of an operator (no host) written to a log of no host, and a name that is no
/// node id taken for one.
#[test]
fn an_alert_that_names_no_host_is_not_journaled() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator, log) = over_memory("journal-nobody", &unix);
    journal(
        &coordinator,
        &[],
        &[halt_of("", NOW), halt_of("Not A Host", NOW)],
    );
    let every = log
        .page(&Query {
            limit: 10,
            ..Query::default()
        })
        .expect("read");
    assert_eq!(every, Vec::new());
}

/// Proves: a host an alert names but the coordinator has not heard is journaled too: its log is
/// read for the observation and the raising is written in it, once however often the alert is
/// observed; when that log cannot be read nothing is written for it, and the next observation
/// does.
///
/// Catches: a halt of a host that never beat that is raised nowhere or at every observation, and
/// a log that fails to read taking the journal down.
#[test]
fn a_host_only_an_alert_names_is_journaled_from_its_own_log() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("journal-named", log.clone(), &unix);
    let facts = HealthFacts {
        read: true,
        ..HealthFacts::default()
    };
    log.fail_reads(true);
    coordinator.journal_alerts(&[halt_of("d9", NOW)], &facts);
    log.fail_reads(false);
    assert_eq!(records_of(&coordinator, "d9"), Vec::new());
    coordinator.journal_alerts(&[halt_of("d9", NOW)], &facts);
    let raised = records_of(&coordinator, "d9");
    assert_eq!(raised.len(), 1);
    assert_eq!(raised[0].code, CODE_ALERT_RAISED);
    coordinator.journal_alerts(&[halt_of("d9", NOW + 15)], &facts);
    assert_eq!(records_of(&coordinator, "d9"), raised);
}

/// Proves: nothing is written when the facts say a log was not read (the alerts were derived from
/// less than the logs hold): not the raising of an alert, and not the end of one that stands; and
/// when the coordinator reads every log again the journal goes on from what the logs hold.
///
/// Catches: an alert cleared because its host's log could not be read, which would write a false
/// end and raise it again at the next observation.
#[test]
fn nothing_is_written_when_a_log_could_not_be_read() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("journal-unread", log.clone(), &unix);
    journal(&coordinator, &["d1"], &[halt_of("d1", NOW)]);
    let standing = records_of(&coordinator, "d1");
    assert_eq!(standing.len(), 1);

    log.fail_reads(true);
    let facts = coordinator.health_facts(&[host("d1")]);
    assert!(!facts.read);
    coordinator.journal_alerts(&[halt_of("d1", NOW), halt_of("d2", NOW)], &facts);
    coordinator.journal_alerts(&[], &facts);
    log.fail_reads(false);
    assert_eq!(records_of(&coordinator, "d1"), standing);
    assert_eq!(records_of(&coordinator, "d2"), Vec::new());

    let healed = coordinator.health_facts(&[host("d1")]);
    assert!(healed.read);
    coordinator.journal_alerts(&[], &healed);
    assert_eq!(records_of(&coordinator, "d1").len(), 2);
}

/// Proves: a log that cannot be written leaves the journal as it was: the raising is tried again
/// at the next observation and written then, and the end of an alert is not logged until its
/// record is written, so the line comes once.
///
/// Catches: a raising lost for good when the first write failed, and an end logged at every try.
#[test]
fn a_record_that_could_not_be_written_is_tried_again() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let log = Arc::new(Faulty::default());
    let (_rig, coordinator) = coordinator("journal-unwritten", log.clone(), &unix);
    let text = Log::default();
    let _guard = text.install();
    log.fail_writes(true);
    journal(&coordinator, &["d1"], &[halt_of("d1", NOW)]);
    assert_eq!(records_of(&coordinator, "d1"), Vec::new());
    log.fail_writes(false);
    journal(&coordinator, &["d1"], &[halt_of("d1", NOW)]);
    assert_eq!(records_of(&coordinator, "d1").len(), 1);

    log.fail_writes(true);
    journal(&coordinator, &["d1"], &[]);
    journal(&coordinator, &["d1"], &[]);
    assert_eq!(records_of(&coordinator, "d1").len(), 1);
    assert_eq!(text.text().matches(r#"alert="cleared""#).count(), 0);
    log.fail_writes(false);
    journal(&coordinator, &["d1"], &[]);
    assert_eq!(records_of(&coordinator, "d1").len(), 2);
    assert_eq!(text.text().matches(r#"alert="cleared""#).count(), 1);
}

/// Proves: the kind of a raised alert is read back from its record's message (the words before the
/// first `: `), whole when the message has no `: `.
///
/// Catches: a kind token that takes the message's own colons.
#[test]
fn the_kind_of_a_raising_is_the_words_before_the_first_colon() {
    let with_message = |message: &str| Record {
        message: message.to_owned(),
        ..Record::default()
    };
    assert_eq!(
        token_of(&with_message("silent_host: d1: not heard: for 400 s")),
        "silent_host"
    );
    assert_eq!(token_of(&with_message("halt")), "halt");
    assert_eq!(token_of(&with_message("")), "");
}

/// Proves: over a coordinator the observation of the alerts journals them: a host silent past
/// the threshold is raised in its log as `silent_host`, critical, once however often it is
/// observed, and when the host heartbeats again the observation clears it and logs the end.
///
/// Catches: a journal nothing calls, and one called by the listing rather than the observation.
#[test]
fn the_observation_of_the_alerts_writes_the_journal() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (rig, coordinator, _log) = over_memory("journal-observed", &unix);
    let text = Log::default();
    let _guard = text.install();
    let who = crate::marks_support::who("d1", "daemon");
    rig.at(2_000);
    coordinator
        .heartbeat_native(who.clone(), beat("1.0"))
        .expect("a heartbeat");
    rig.at(2_400);
    unix.store(NOW + 400, Ordering::SeqCst);
    coordinator
        .list_alerts(
            &crate::marks_support::operator(),
            proto::ListAlertsRequest {},
        )
        .expect("listed");
    assert_eq!(records_of(&coordinator, "d1"), Vec::new());
    coordinator.observe_alerts().expect("observed");
    coordinator.observe_alerts().expect("observed");
    let raised = records_of(&coordinator, "d1");
    let [one] = raised.as_slice() else {
        panic!("one record: {raised:?}");
    };
    assert_eq!(
        (
            one.code.as_str(),
            one.severity.as_str(),
            one.component.as_str(),
            one.time_unix
        ),
        (CODE_ALERT_RAISED, "critical", "host", NOW + 400)
    );
    assert!(
        one.message
            .starts_with("silent_host: d1 has not heartbeated for 400 s")
    );

    rig.at(2_500);
    unix.store(NOW + 500, Ordering::SeqCst);
    coordinator
        .heartbeat_native(who, beat("1.0"))
        .expect("a heartbeat");
    coordinator.observe_alerts().expect("observed");
    let ended = records_of(&coordinator, "d1");
    assert_eq!(
        ended
            .iter()
            .map(|record| record.code.as_str())
            .collect::<Vec<_>>(),
        [CODE_ALERT_RAISED, CODE_ALERT_CLEARED]
    );
    assert_eq!(ended[1].about, ended[0].event_id);
    assert!(
        text.text()
            .contains(r#"alert="cleared" kind=silent_host host=d1"#),
        "{}",
        text.text()
    );
}
