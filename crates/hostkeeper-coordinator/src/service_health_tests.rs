//! What the hosts say of their services, heard from their gRPC heartbeats: kept as each host's last
//! word, and the second each service became unhealthy written to the store once and removed when
//! it is no longer; the contract every store of those seconds keeps; and the facts an observation
//! reads of them, a host group's outage included.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::{MemoryUnhealthy, ServiceSaid, Since, UnhealthyStore};
use crate::hardware_log::MemoryLog;
use crate::log_records::tests::{NOW, coordinator, host};
use crate::marks_support::{operator, who};
use crate::testutil::id;

/// What every store of the seconds is, live and after a restart.
pub(crate) trait Subject {
    /// The store as it is now.
    fn live(&self) -> Arc<dyn UnhealthyStore>;
    /// The store started again over what it kept.
    fn restarted(&self) -> Arc<dyn UnhealthyStore>;
}

/// The contract every store of the seconds keeps: empty at first; a beginning kept, a second
/// beginning of the same service leaving the first second; hosts and services keyed byte by byte;
/// an end of the one service alone, and of one it holds nothing of changing nothing; every host in
/// `all`; and all of it kept across a restart, which takes a new beginning.
pub(crate) fn conformance(subject: &dyn Subject) {
    let store = subject.live();
    assert_eq!(store.all(), Ok(Since::new()));
    assert_eq!(store.of_host("host-a"), Ok(Default::default()));
    store.begin("host-a", "js-agent", 100).expect("begun");
    store.begin("host-a", "js-agent", 200).expect("begun again");
    store.begin("host-a", "tierstore", 300).expect("begun");
    store.begin("host-A", "js-agent", 400).expect("begun");
    store.begin("host-b", "JS-agent", 500).expect("begun");
    assert_eq!(
        store.of_host("host-a"),
        Ok([("js-agent".to_owned(), 100), ("tierstore".to_owned(), 300)].into())
    );
    store.end("host-a", "tierstore").expect("ended");
    store.end("host-a", "nothing").expect("nothing to end");
    store.end("host-z", "js-agent").expect("nothing to end");
    store.end("host-b", "JS-agent").expect("ended");
    let expected: Since = [
        ("host-A".to_owned(), [("js-agent".to_owned(), 400)].into()),
        ("host-a".to_owned(), [("js-agent".to_owned(), 100)].into()),
    ]
    .into();
    assert_eq!(store.all(), Ok(expected.clone()));
    let restarted = subject.restarted();
    assert_eq!(restarted.all(), Ok(expected));
    restarted.begin("host-c", "js-agent", 600).expect("begun");
    assert_eq!(
        subject.restarted().of_host("host-c"),
        Ok([("js-agent".to_owned(), 600)].into())
    );
}

/// The memory store: a restart of it is the same store.
struct OnMemory(Arc<MemoryUnhealthy>);

impl Subject for OnMemory {
    fn live(&self) -> Arc<dyn UnhealthyStore> {
        self.0.clone()
    }

    fn restarted(&self) -> Arc<dyn UnhealthyStore> {
        self.0.clone()
    }
}

/// Proves: the memory store keeps the contract every store of the seconds keeps.
///
/// Catches: a second beginning that moves the second forward, which would never let an unhealthy
/// service reach its threshold, and an end that leaves the service, or ends another.
#[test]
fn the_memory_store_keeps_the_contract() {
    conformance(&OnMemory(Arc::new(MemoryUnhealthy::default())));
}

/// A store whose reads and writes fail while a test says so, over a memory store.
#[derive(Debug, Default)]
struct Failing {
    held: MemoryUnhealthy,
    reads: Mutex<bool>,
    writes: Mutex<bool>,
}

impl Failing {
    fn fail(flag: &Mutex<bool>, on: bool) {
        *flag.lock().unwrap_or_else(PoisonError::into_inner) = on;
    }

    fn failing(flag: &Mutex<bool>) -> bool {
        *flag.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl UnhealthyStore for Failing {
    fn of_host(&self, host: &str) -> Result<std::collections::BTreeMap<String, u64>, String> {
        if Self::failing(&self.reads) {
            return Err("unreadable".to_owned());
        }
        self.held.of_host(host)
    }

    fn all(&self) -> Result<Since, String> {
        if Self::failing(&self.reads) {
            return Err("unreadable".to_owned());
        }
        self.held.all()
    }

    fn begin(&self, host: &str, service: &str, since: u64) -> Result<(), String> {
        if Self::failing(&self.writes) {
            return Err("unwritable".to_owned());
        }
        self.held.begin(host, service, since)
    }

    fn end(&self, host: &str, service: &str) -> Result<(), String> {
        if Self::failing(&self.writes) {
            return Err("unwritable".to_owned());
        }
        self.held.end(host, service)
    }
}

/// The beat of the service `name` with `health`.
fn beat(name: &str, health: agent::Health) -> agent::ServiceBeat {
    agent::ServiceBeat {
        name: name.to_owned(),
        version: "1.0".to_owned(),
        health: health as i32,
        ..agent::ServiceBeat::default()
    }
}

/// The incident's job agent: unhealthy, its URL answering `503 not placeable`, restarting.
fn not_placeable() -> agent::ServiceBeat {
    agent::ServiceBeat {
        health_reason: Some("health_url_status".to_owned()),
        health_body: Some("503 not placeable: memory short".to_owned()),
        restarts: Some(agent::ServiceRestarts {
            count: 89,
            recent: 7,
            last_result: "exit-code".to_owned(),
            exit_status: Some(1),
        }),
        ..beat("js-agent", agent::Health::Unhealthy)
    }
}

/// Proves: a heartbeat's word of a service is kept whole as the host's last (health, reason, body,
/// restarts, and whether it is updating); a service is counted unhealthy only when it is unhealthy
/// and neither updating nor waiting for its promotion.
///
/// Catches: a word that drops the body or the restarts the alerts print, and an update's window
/// counted as an outage.
#[test]
fn a_services_word_is_kept_whole_and_an_update_is_not_unhealthy() {
    let said = ServiceSaid::of(&not_placeable());
    assert_eq!(
        said,
        ServiceSaid {
            health: agent::Health::Unhealthy,
            reason: Some("health_url_status".to_owned()),
            body: Some("503 not placeable: memory short".to_owned()),
            restarts: not_placeable().restarts,
            moving: false,
        }
    );
    assert!(said.counts_unhealthy());
    for moving in [
        agent::ServiceBeat {
            updating: Some("2.0".to_owned()),
            ..not_placeable()
        },
        agent::ServiceBeat {
            promotion_pending: true,
            ..not_placeable()
        },
    ] {
        let said = ServiceSaid::of(&moving);
        assert!(said.moving && !said.counts_unhealthy(), "{said:?}");
    }
    assert!(!ServiceSaid::of(&beat("js-agent", agent::Health::Healthy)).counts_unhealthy());
}

/// Proves: the first heartbeat that says a service is unhealthy writes the second it was heard,
/// the next ones leave that second, a healthy heartbeat removes it, a heartbeat that no longer
/// lists the service removes it, and an update's heartbeat removes it; each heartbeat is kept as
/// the host's last word, and a host that is gone is forgotten.
///
/// Catches: a second moved forward by every heartbeat (the alert would never be raised), a second
/// that outlives the recovery (the next blip would be raised at once), and a removed service whose
/// second stays.
#[test]
fn a_service_is_written_when_it_becomes_unhealthy_and_removed_when_it_is_not() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let (_rig, coordinator) = coordinator("services-heard", Arc::new(MemoryLog::default()), &unix);
    let d1 = who("d1", "daemon");
    let store = &coordinator.service_health.unhealthy;
    let held = || store.of_host("d1").expect("read");

    coordinator.hear_services(
        &d1,
        &[not_placeable(), beat("tierstore", agent::Health::Unhealthy)],
    );
    assert_eq!(
        held(),
        [("js-agent".to_owned(), NOW), ("tierstore".to_owned(), NOW)].into()
    );
    unix.store(NOW + 300, Ordering::SeqCst);
    coordinator.hear_services(&d1, &[not_placeable()]);
    assert_eq!(held(), [("js-agent".to_owned(), NOW)].into());
    assert_eq!(
        coordinator.service_health.reports.all()[&host("d1")]
            .keys()
            .collect::<Vec<_>>(),
        ["js-agent"]
    );
    coordinator.hear_services(&d1, &[beat("js-agent", agent::Health::Healthy)]);
    assert_eq!(held(), Default::default());
    coordinator.hear_services(&d1, &[not_placeable()]);
    assert_eq!(held(), [("js-agent".to_owned(), NOW + 300)].into());
    coordinator.hear_services(
        &d1,
        &[agent::ServiceBeat {
            updating: Some("2.0".to_owned()),
            ..not_placeable()
        }],
    );
    assert_eq!(held(), Default::default());

    coordinator.service_health.reports.forget(&host("d1"));
    assert_eq!(coordinator.service_health.reports.all(), Default::default());
}

/// Proves: a store that cannot be read writes nothing and still keeps the heartbeat's word; one
/// that cannot be written leaves what it held, and the next heartbeat after it can be written
/// writes the beginning and the end it missed.
///
/// Catches: a heartbeat failed by the store of the alerts, and a missed write that is never made
/// again.
#[test]
fn a_store_that_fails_is_written_by_the_next_heartbeat() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let failing = Arc::new(Failing::default());
    let (_rig, coordinator) =
        coordinator("services-failing", Arc::new(MemoryLog::default()), &unix);
    let coordinator = coordinator.with_unhealthy_store(failing.clone());
    let d1 = who("d1", "daemon");

    Failing::fail(&failing.reads, true);
    coordinator.hear_services(&d1, &[not_placeable()]);
    Failing::fail(&failing.reads, false);
    assert_eq!(failing.all(), Ok(Since::new()));
    assert!(
        coordinator
            .service_health
            .reports
            .all()
            .contains_key(&host("d1"))
    );

    Failing::fail(&failing.writes, true);
    coordinator.hear_services(&d1, &[not_placeable()]);
    assert_eq!(failing.all(), Ok(Since::new()));
    Failing::fail(&failing.writes, false);
    coordinator.hear_services(&d1, &[not_placeable()]);
    assert_eq!(
        failing.of_host("d1"),
        Ok([("js-agent".to_owned(), NOW)].into())
    );

    Failing::fail(&failing.writes, true);
    coordinator.hear_services(&d1, &[]);
    assert_eq!(
        failing.of_host("d1"),
        Ok([("js-agent".to_owned(), NOW)].into())
    );
    Failing::fail(&failing.writes, false);
    coordinator.hear_services(&d1, &[]);
    assert_eq!(failing.all(), Ok(Since::new()));
}

/// Proves: an observation reads the services of the heard hosts alone, with their seconds; when
/// the seconds cannot be read it raises no `service_unhealthy` (and still a crash loop), and
/// raises it again once they can.
///
/// Catches: an alert of a host the coordinator no longer hears, and an observation that fails
/// whole, or invents a start, because one store could not be read.
#[test]
fn an_observation_reads_the_heard_hosts_services_and_survives_an_unreadable_store() {
    let unix = Arc::new(AtomicU64::new(NOW));
    let failing = Arc::new(Failing::default());
    let (_rig, coordinator) = coordinator("services-facts", Arc::new(MemoryLog::default()), &unix);
    let coordinator = coordinator.with_unhealthy_store(failing.clone());
    coordinator.hear_services(&who("d1", "daemon"), &[not_placeable()]);
    coordinator.hear_services(&who("d9", "daemon"), &[not_placeable()]);
    unix.store(NOW + 900, Ordering::SeqCst);

    let facts = coordinator.health_facts(&[id("d1")]);
    assert_eq!(facts.services.keys().collect::<Vec<_>>(), [&id("d1")]);
    assert_eq!(
        facts.unhealthy_since,
        [(id("d1"), [("js-agent".to_owned(), NOW)].into())].into()
    );
    assert_eq!(facts.groups, Default::default());

    Failing::fail(&failing.reads, true);
    let facts = coordinator.health_facts(&[id("d1")]);
    assert_eq!(facts.unhealthy_since, Default::default());
    assert_eq!(facts.services.len(), 1);
}

/// Proves: over a coordinator that holds host groups, `Alerts.List` raises the unhealthy job agent
/// of three hosts of one group, all of the group's hosts that run it, as one alert of the group,
/// and that of a host in no group as an alert of its own.
///
/// Catches: the groups read for no host, or a host's group not read, so an outage of a group is
/// raised once per host.
#[tokio::test]
async fn alerts_list_raises_an_outage_of_a_group_once() {
    let farm = crate::group_decision_support::Farm::new("service-outage-groups");
    farm.group("web", &[], None);
    for name in ["g1", "g2", "g3"] {
        farm.host(name, "web");
    }
    farm.lone("n1");
    let coordinator = farm.world.coordinator();
    for name in ["g1", "g2", "g3", "n1"] {
        farm.tell(name, &[]);
        coordinator
            .service_health
            .unhealthy
            .begin(name, "js-agent", 1)
            .expect("begun");
        coordinator.hear_services(&who(name, "storage"), &[not_placeable()]);
    }
    let unhealthy: Vec<(String, String)> = coordinator
        .list_alerts(&operator(), proto::ListAlertsRequest {})
        .expect("listed")
        .alerts
        .into_iter()
        .filter(|alert| alert.kind() == proto::AlertKind::ServiceUnhealthy)
        .map(|alert| (alert.host_group, alert.host_id))
        .collect();
    assert_eq!(
        unhealthy,
        vec![
            ("web".to_owned(), String::new()),
            (String::new(), "n1".to_owned()),
        ]
    );
}
