//! What the coordinator does with the health of a heartbeat ([`Coordinator::hear_health`]): the
//! feature that gates it, what is written, kept and judged, what is dropped, and what each failure
//! of the log or the baselines leaves. The answer over gRPC is in `grpc/tests/host_health.rs`.
//! Each test's coordinator reads a fixed time.

use std::collections::BTreeMap;
use std::sync::Arc;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::HostId;

use super::{FACT, FEATURE, HealthReports};
use crate::baseline::{BaselineStore, HostBaseline};
use crate::features::{FEATURES, GATED_FIELDS, OFFERED, offered, sends};
use crate::hardware_log::tests::{event, health};
use crate::hardware_log::{HardwareLog, Query, Record};
use crate::marks_support::who;
use crate::service::Coordinator;
use crate::testutil::{OPERATOR, Rig, ops_of};

/// The time the coordinators of these tests read.
const NOW: u64 = 1_800_000_000;

/// The host `name`.
fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// A coordinator on a directory of its own, reading [`NOW`].
fn coordinator(name: &str) -> (Rig, Coordinator) {
    let rig = Rig::new(name);
    let unix: crate::audit_file::UnixClock = Arc::new(|| NOW);
    let coordinator = Rig::start(&rig.dir, &rig.clock).with_ops(ops_of(&rig.dir).with_unix(unix));
    (rig, coordinator)
}

/// The ids of the records of `id`'s log, in the log's order.
fn logged(coordinator: &Coordinator, id: &str) -> Vec<String> {
    coordinator
        .host_records(&host(id))
        .expect("read")
        .into_iter()
        .map(|record| record.event_id)
        .collect()
}

/// How many health reports the status counts as dropped.
fn dropped(coordinator: &Coordinator) -> Option<u64> {
    let status = coordinator.status(Some(OPERATOR)).expect("status");
    status.extras_dropped.get(FACT).copied()
}

/// A hardware log that cannot be written.
struct Unwritable;

impl HardwareLog for Unwritable {
    fn write(&self, _: &[Record]) -> Result<(), String> {
        Err("the log cannot be written".to_owned())
    }

    fn page(&self, _: &Query) -> Result<Vec<Record>, String> {
        Ok(Vec::new())
    }
}

/// A store of baselines that cannot be read.
struct Unreadable;

impl BaselineStore for Unreadable {
    fn get(&self, _: &str) -> Result<Option<HostBaseline>, String> {
        Err("the baselines cannot be read".to_owned())
    }

    fn all(&self) -> Result<BTreeMap<String, HostBaseline>, String> {
        Ok(BTreeMap::new())
    }

    fn put(&self, _: &str, _: &HostBaseline) -> Result<(), String> {
        Ok(())
    }
}

/// Proves: the feature is `host-health-v1`, advertised and offered to every agent that announces
/// features, and `health_written` is an answer field only of an agent that agreed it.
///
/// Catches: the feature read and not advertised, which no daemon would then be told to send; and
/// `health_written` sent to an agent that did not agree the feature.
#[test]
fn the_feature_is_advertised_offered_and_gates_health_written() {
    assert_eq!(FEATURE, "host-health-v1");
    assert!(FEATURES.contains(&FEATURE));
    assert!(OFFERED.contains(&FEATURE));
    assert!(offered(FEATURE, true));
    assert!(offered(FEATURE, false));
    assert!(GATED_FIELDS.contains(&("health_written", FEATURE)));
    assert!(!sends("health_written", None));
    assert!(!sends(
        "health_written",
        Some(["halt-v1".to_owned()].as_slice())
    ));
    assert!(sends(
        "health_written",
        Some([FEATURE.to_owned()].as_slice())
    ));
}

/// Catches: `host-health-v1` advertised and not acted on: the health of a host that announces it
/// is written and its records named, and the same health of a host that does not announce it is
/// neither.
pub(crate) fn host_health_v1_is_acted_on() {
    let (_rig, coordinator) = coordinator("host-health-acted-on");
    let sent = health(vec![event("sel:01a4@1790000000")]);
    let heard = coordinator.hear_health(&who("d1", "storage"), true, Some(sent.clone()));
    assert_eq!(heard, ["sel:01a4@1790000000"]);
    assert_eq!(logged(&coordinator, "d1"), ["sel:01a4@1790000000"]);
    let silent = coordinator.hear_health(&who("d2", "storage"), false, Some(sent));
    assert_eq!(silent, Vec::<String>::new());
    assert_eq!(logged(&coordinator, "d2"), Vec::<String>::new());
}

/// Proves: the health of a heartbeat from a daemon that announced the feature is written to the
/// host's log (every event id named, in the health's order), kept as the host's last health, and its
/// boot is judged into the host's baseline; a second health replaces the first as the last, and a
/// record sent again is named written and logged once.
///
/// Catches: a health kept and not written, one written and not named (which the daemon would send
/// again for ever), and a repeat that doubles a record.
#[test]
fn a_heard_health_is_written_named_kept_and_judged() {
    let (_rig, coordinator) = coordinator("host-health-heard");
    let who = who("s1", "storage");
    let first = health(vec![event("sel:01"), event("sel:02")]);
    assert_eq!(
        coordinator.hear_health(&who, true, Some(first.clone())),
        ["sel:01", "sel:02"]
    );
    assert_eq!(coordinator.health.reports.last(&host("s1")), Some(first));
    assert_eq!(logged(&coordinator, "s1").len(), 2);
    let baseline = coordinator
        .health
        .baselines
        .get("s1")
        .expect("read")
        .expect("held");
    assert_eq!(baseline.boot_id, "b7c1");

    let second = health(vec![event("sel:02")]);
    assert_eq!(
        coordinator.hear_health(&who, true, Some(second.clone())),
        ["sel:02"]
    );
    assert_eq!(coordinator.health.reports.last(&host("s1")), Some(second));
    assert_eq!(logged(&coordinator, "s1").len(), 2);
}

/// Proves: nothing is written, kept or judged for a daemon that did not announce the feature, for
/// a coordinator that does not advertise it, and for a heartbeat that carries no health (which
/// leaves the last health as it was).
///
/// Catches: a coordinator that keeps what a daemon did not agree to send, one that answers
/// `health_written` for a feature it does not advertise, and a heartbeat without health that
/// forgets the last one.
#[test]
fn nothing_is_heard_without_the_announcement_the_advertisement_or_a_health() {
    let (_rig, coordinator) = coordinator("host-health-unheard");
    let who = who("s1", "storage");
    let sent = health(vec![event("sel:01")]);
    assert_eq!(
        coordinator.hear_health(&who, false, Some(sent.clone())),
        Vec::<String>::new()
    );
    assert_eq!(coordinator.health.reports.all(), BTreeMap::new());
    assert_eq!(logged(&coordinator, "s1"), Vec::<String>::new());
    assert_eq!(coordinator.health.baselines.all(), Ok(BTreeMap::new()));

    let (_rig, unadvertising) = coordinator_without_the_feature("host-health-unadvertised");
    assert_eq!(
        unadvertising.hear_health(&who, true, Some(sent.clone())),
        Vec::<String>::new()
    );
    assert_eq!(unadvertising.health.reports.all(), BTreeMap::new());
    assert_eq!(logged(&unadvertising, "s1"), Vec::<String>::new());
    assert_eq!(unadvertising.health.baselines.all(), Ok(BTreeMap::new()));

    assert_eq!(
        coordinator.hear_health(&who, true, None),
        Vec::<String>::new()
    );
    assert_eq!(
        coordinator.hear_health(&who, true, Some(sent.clone())),
        ["sel:01"]
    );
    assert_eq!(
        coordinator.hear_health(&who, true, None),
        Vec::<String>::new()
    );
    assert_eq!(coordinator.health.reports.last(&host("s1")), Some(sent));
}

/// A coordinator that advertises every feature but the one of host health.
fn coordinator_without_the_feature(name: &str) -> (Rig, Coordinator) {
    let (rig, coordinator) = coordinator(name);
    let others: Vec<&str> = FEATURES
        .iter()
        .copied()
        .filter(|name| *name != FEATURE)
        .collect();
    (rig, coordinator.with_features(&others))
}

/// Proves: a health that breaks a bound (seven records, one over the six a heartbeat carries) is
/// dropped whole: none of its records is written or named, it is not kept, nothing of it is
/// judged, and it is counted as the dropped fact `health`.
///
/// Catches: a health cut to its bounds, one half written, and a refused health that goes uncounted.
#[test]
fn a_health_over_a_bound_is_dropped_whole_and_counted() {
    let (_rig, coordinator) = coordinator("host-health-bound");
    let who = who("s1", "storage");
    let events = (0..7).map(|n| event(&format!("sel:{n:02}"))).collect();
    assert_eq!(dropped(&coordinator), None);
    assert_eq!(
        coordinator.hear_health(&who, true, Some(health(events))),
        Vec::<String>::new()
    );
    assert_eq!(dropped(&coordinator), Some(1));
    assert_eq!(logged(&coordinator, "s1"), Vec::<String>::new());
    assert_eq!(coordinator.health.reports.all(), BTreeMap::new());
    assert_eq!(coordinator.health.baselines.all(), Ok(BTreeMap::new()));
}

/// Proves: a log that cannot be written names no record written (the daemon sends them again), yet
/// the health is kept as the host's last and its boot is judged.
///
/// Catches: records named written that no log holds, and a last health lost with a log's outage.
#[test]
fn a_log_that_cannot_be_written_names_no_record_and_the_health_is_kept() {
    let (_rig, coordinator) = coordinator("host-health-no-log");
    let coordinator = coordinator.with_hardware_log(Arc::new(Unwritable));
    let who = who("s1", "storage");
    let sent = health(vec![event("sel:01")]);
    assert_eq!(
        coordinator.hear_health(&who, true, Some(sent.clone())),
        Vec::<String>::new()
    );
    assert_eq!(coordinator.health.reports.last(&host("s1")), Some(sent));
    assert!(
        coordinator
            .health
            .baselines
            .get("s1")
            .expect("read")
            .is_some()
    );
}

/// Proves: baselines that cannot be read do not fail the heartbeat: the records are written and
/// named, and the health is kept.
///
/// Catches: a store's outage that stops the host's records reaching its log.
#[test]
fn baselines_that_cannot_be_read_do_not_stop_the_records() {
    let (_rig, coordinator) = coordinator("host-health-no-baselines");
    let coordinator = coordinator.with_baselines(Arc::new(Unreadable));
    let who = who("s1", "storage");
    let sent = health(vec![event("sel:01")]);
    assert_eq!(
        coordinator.hear_health(&who, true, Some(sent.clone())),
        ["sel:01"]
    );
    assert_eq!(logged(&coordinator, "s1"), ["sel:01"]);
    assert_eq!(coordinator.health.reports.last(&host("s1")), Some(sent));
}

/// Proves: the reports are kept by host, answered whole, replaced by a later one, and forgotten for
/// the host that is gone, which leaves the others.
///
/// Catches: a report kept under another host, and a forgotten host that is still answered.
#[test]
fn the_reports_are_kept_by_host_and_forgotten() {
    let reports = HealthReports::default();
    let (a, b) = (host("a-1"), host("b-1"));
    assert_eq!(reports.last(&a), None);
    let first = agent::HostHealth {
        boot_id: "b1".to_owned(),
        ..agent::HostHealth::default()
    };
    let second = agent::HostHealth {
        boot_id: "b2".to_owned(),
        ..agent::HostHealth::default()
    };
    reports.note(&a, first.clone());
    reports.note(&b, second.clone());
    assert_eq!(
        reports.all(),
        BTreeMap::from([(a.clone(), first), (b.clone(), second.clone())])
    );
    reports.note(&a, second.clone());
    assert_eq!(reports.last(&a), Some(second.clone()));
    reports.forget(&a);
    assert_eq!(reports.all(), BTreeMap::from([(b, second)]));
}

/// Proves: a health that lists no source keeps the sources of the health before it, with every
/// other field its own; a health that lists sources replaces them whole; and the first health of a
/// host that lists none keeps none.
///
/// Catches: a heartbeat that left its sources out to keep its bound (`fit`'s drop order) read as
/// every source monitored, which would end the host's `host_not_monitored` alerts and raise them
/// again at its next heartbeat; and sources of one host kept for another.
#[test]
fn a_health_with_no_sources_keeps_the_sources_before_it() {
    let reports = HealthReports::default();
    let (a, b) = (host("a-1"), host("b-1"));
    let source = |name: &str, status: agent::SourceStatus| agent::SourceState {
        source: name.to_owned(),
        status: status.into(),
        reason: String::new(),
    };
    let unsupported = vec![source("rasdaemon", agent::SourceStatus::Unsupported)];
    let in_boot = |boot: &str, sources: Vec<agent::SourceState>| agent::HostHealth {
        boot_id: boot.to_owned(),
        sources,
        ..agent::HostHealth::default()
    };
    reports.note(&b, in_boot("b0", Vec::new()));
    assert_eq!(reports.last(&b), Some(in_boot("b0", Vec::new())));
    reports.note(&a, in_boot("b1", unsupported.clone()));
    reports.note(&a, in_boot("b2", Vec::new()));
    assert_eq!(reports.last(&a), Some(in_boot("b2", unsupported)));
    assert_eq!(reports.last(&b), Some(in_boot("b0", Vec::new())));
    let read = vec![source("smart", agent::SourceStatus::Ok)];
    reports.note(&a, in_boot("b2", read.clone()));
    assert_eq!(reports.last(&a), Some(in_boot("b2", read)));
}
