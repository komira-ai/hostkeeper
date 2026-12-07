//! The likely cause of a service alert: the incident's crash-looping job agent names the DIMM the
//! host lost, the memory alert names the service alerts it caused, and nothing is linked across
//! hosts, across boots, from a warning or a full disk, or outside the window. Pure: the records,
//! the services and the time are given.

use std::cmp::Reverse;
use std::time::Duration;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::HostId;

use crate::alerts::log_alerts::HealthFacts;
use crate::alerts::{Alert, At, EnrollmentFacts, Kind, Thresholds, derive};
use crate::fleet::{Fleet, QUIET_START};
use crate::hardware_log::Record;
use crate::ops::OpsState;
use crate::service_health::ServiceSaid;
use crate::testutil::{kbf_services, secs};

/// The unix time of the observations of these tests.
const UNIX: u64 = 1_800_000_000;

/// When the boot the hosts are in began: 15 minutes before the observation.
const BOOTED: u64 = UNIX - 900;

/// The host `name`.
fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// The incident's capacity record of `name`: memory 16 GiB short since the boot `boot`, DIMM D1
/// empty, written by the coordinator's baseline after the boot.
fn short(name: &str, boot: &str) -> Record {
    Record {
        host_id: name.to_owned(),
        event_id: format!("baseline:{name}:{boot}:memory"),
        time_unix: BOOTED + 180,
        observed_unix: BOOTED + 180,
        boot_id: boot.to_owned(),
        component: "memory".to_owned(),
        subject: "DIMM D1".to_owned(),
        severity: "warning".to_owned(),
        state: "asserted".to_owned(),
        source: "baseline".to_owned(),
        code: "capacity_short".to_owned(),
        message: "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB; DIMM D1 empty"
            .to_owned(),
        ..Record::default()
    }
}

/// The incident's BMC record of `name`: an uncorrectable ECC error on DIMM D1 at `time`, read in
/// the boot `b2` about the boot before.
fn ecc(name: &str, time: u64, severity: &str) -> Record {
    Record {
        host_id: name.to_owned(),
        event_id: format!("sel:01a4@{time}"),
        time_unix: time,
        observed_unix: BOOTED + 300,
        boot_id: "b2".to_owned(),
        of_previous_boot: true,
        component: "memory".to_owned(),
        subject: "DIMM D1".to_owned(),
        severity: severity.to_owned(),
        state: "event".to_owned(),
        source: "sel".to_owned(),
        code: "memory_uncorrectable".to_owned(),
        message: "Uncorrectable ECC error on DIMM D1".to_owned(),
        ..Record::default()
    }
}

/// A failing disk of `name`, critical, read in the boot `b2`.
fn disk(name: &str) -> Record {
    Record {
        event_id: "smart:nvme1n1".to_owned(),
        component: "disk".to_owned(),
        subject: "nvme1n1".to_owned(),
        severity: "critical".to_owned(),
        source: "smart".to_owned(),
        code: "disk_failing".to_owned(),
        message: "nvme1n1 failing".to_owned(),
        state: "asserted".to_owned(),
        ..short(name, "b2")
    }
}

/// The job agent of the incident: unhealthy for 20 minutes with `503 not placeable`, its units
/// restarted 89 times, 7 of them in the last 10 minutes.
fn looping() -> ServiceSaid {
    ServiceSaid {
        health: agent::Health::Unhealthy,
        reason: Some("health_url_status".to_owned()),
        body: Some("503 not placeable: memory short".to_owned()),
        restarts: Some(agent::ServiceRestarts {
            count: 89,
            recent: 7,
            last_result: "exit-code".to_owned(),
            exit_status: Some(1),
        }),
        moving: false,
    }
}

/// The facts of hosts `names`, each in the boot `b2` that began at [`BOOTED`], each running the
/// job agent of [`looping`] unhealthy for 20 minutes, `records` their logs.
fn facts(names: &[&str], mut records: Vec<Record>) -> EnrollmentFacts {
    records.sort_by_key(|record| Reverse(record.place()));
    let mut health = HealthFacts {
        read: true,
        ..HealthFacts::default()
    };
    for name in names {
        let id = host(name);
        health.records.insert(
            id.clone(),
            records
                .iter()
                .filter(|record| record.host_id == *name)
                .cloned()
                .collect(),
        );
        health.last.insert(
            id.clone(),
            agent::HostHealth {
                boot_id: "b2".to_owned(),
                boot_unix: BOOTED,
                ..agent::HostHealth::default()
            },
        );
        health
            .services
            .insert(id.clone(), [("js-agent".to_owned(), looping())].into());
        health
            .unhealthy_since
            .insert(id, [("js-agent".to_owned(), UNIX - 1_200)].into());
    }
    EnrollmentFacts {
        health,
        ..EnrollmentFacts::default()
    }
}

/// The alerts of `enrollment` at [`UNIX`].
fn derived(enrollment: &EnrollmentFacts) -> Vec<Alert> {
    derive(
        &Fleet::new(Duration::ZERO, QUIET_START),
        &OpsState::default(),
        &kbf_services(),
        enrollment,
        At {
            now: secs(1_000),
            unix: UNIX,
        },
        &Thresholds::default(),
    )
}

/// Each alert's kind, host and likely cause.
fn causes(alerts: &[Alert]) -> Vec<(Kind, String, String)> {
    alerts
        .iter()
        .map(|alert| {
            (
                alert.subject.kind,
                alert.subject.host.clone(),
                alert.said.likely_cause.clone(),
            )
        })
        .collect()
}

/// The cause the incident's memory record is, as an effect names it.
const SHORT: &str = "capacity_regressed: d1: Memory 16 GiB short: MemTotal 251543660 kB, was \
                     268320876 kB; DIMM D1 empty";

/// Proves: the incident's crash-looping and unhealthy job agent, on a host whose memory came up
/// short of its baseline in the boot it is in, each name that alert, and so the lost DIMM, as
/// their likely cause, though the short memory was found after the service went bad; and the
/// memory alert names both as what it is the likely cause of.
///
/// Catches: a service alert of the incident that names no cause, so the operator chases the job
/// agent instead of the DIMM, and a join that needs the cause to come first.
#[test]
fn a_crash_loop_on_a_host_short_of_memory_names_the_lost_dimm() {
    let alerts = derived(&facts(&["d1"], vec![short("d1", "b2")]));
    assert_eq!(
        causes(&alerts),
        vec![
            (
                Kind::CapacityRegressed,
                "d1".to_owned(),
                "likely cause of service_unhealthy of js-agent, service_crash_loop of js-agent"
                    .to_owned()
            ),
            (Kind::ServiceUnhealthy, "d1".to_owned(), SHORT.to_owned()),
            (Kind::ServiceCrashLoop, "d1".to_owned(), SHORT.to_owned()),
        ]
    );
}

/// Proves: the same crash loop on a host whose log holds no hardware alert names no cause, and
/// raises nothing else.
///
/// Catches: a cause invented for every service alert, which would send an operator to look at
/// sound hardware.
#[test]
fn a_crash_loop_with_no_hardware_alert_names_no_cause() {
    let alerts = derived(&facts(&["d1"], Vec::new()));
    assert_eq!(
        causes(&alerts),
        vec![
            (Kind::ServiceUnhealthy, "d1".to_owned(), String::new()),
            (Kind::ServiceCrashLoop, "d1".to_owned(), String::new()),
        ]
    );
}

/// Proves: a critical BMC record of the boot before is a cause when it happened at most
/// `--alert-cause-window-secs` (600 s) before the boot, and not one second earlier; with both
/// it and the short memory, an effect names both, the fault first.
///
/// Catches: an old fault the BMC still lists, read at boot, blamed for today's crash loop, and a
/// window compared with `>`.
#[test]
fn a_record_of_the_boot_before_is_a_cause_within_the_window() {
    let both = derived(&facts(
        &["d1"],
        vec![ecc("d1", BOOTED - 600, "critical"), short("d1", "b2")],
    ));
    assert_eq!(
        both.iter()
            .filter(|alert| alert.subject.kind == Kind::ServiceCrashLoop)
            .map(|alert| alert.said.likely_cause.as_str())
            .collect::<Vec<_>>(),
        [format!(
            "hardware_fault: d1: Uncorrectable ECC error on DIMM D1; {SHORT}"
        )]
    );
    let early = derived(&facts(&["d1"], vec![ecc("d1", BOOTED - 601, "critical")]));
    assert_eq!(
        causes(&early),
        vec![
            (Kind::HardwareFault, "d1".to_owned(), String::new()),
            (Kind::ServiceUnhealthy, "d1".to_owned(), String::new()),
            (Kind::ServiceCrashLoop, "d1".to_owned(), String::new()),
        ]
    );
}

/// Proves: no link from a `hardware_fault` that is a warning, a critical `storage_failing`, a
/// short memory of another boot than the host's now, another host's short memory, or to a host
/// whose last health named no boot.
///
/// Catches: a link of no time or place, where a wrong link is worse than none: a corrected-error
/// warning or a full disk blamed for a crash loop, yesterday's boot blamed for today's, and one
/// host's fault pinned on another's service.
#[test]
fn nothing_is_linked_across_hosts_boots_or_from_a_warning_or_a_disk() {
    let unlinked = |enrollment: &EnrollmentFacts| {
        derived(enrollment)
            .iter()
            .filter(|alert| !alert.said.likely_cause.is_empty())
            .map(|alert| alert.subject.kind)
            .collect::<Vec<_>>()
    };
    assert_eq!(
        unlinked(&facts(&["d1"], vec![ecc("d1", BOOTED - 60, "warning")])),
        Vec::new()
    );
    assert_eq!(unlinked(&facts(&["d1"], vec![disk("d1")])), Vec::new());
    assert_eq!(
        unlinked(&facts(&["d1"], vec![short("d1", "b1")])),
        Vec::new()
    );
    assert_eq!(
        unlinked(&facts(&["d1", "d2"], vec![short("d2", "b2")])),
        vec![
            Kind::CapacityRegressed,
            Kind::ServiceUnhealthy,
            Kind::ServiceCrashLoop
        ]
    );
    let d2_only = derived(&facts(&["d1", "d2"], vec![short("d2", "b2")]));
    assert!(
        d2_only
            .iter()
            .filter(|alert| alert.subject.host == "d1")
            .all(|alert| alert.said.likely_cause.is_empty())
    );
    let mut no_boot = facts(&["d1"], vec![short("d1", "b2")]);
    no_boot.health.last.clear();
    assert_eq!(unlinked(&no_boot), Vec::new());
}

/// Proves: an outage of a group (one alert that names no host) gets no likely cause, though a host
/// of it is short of memory.
///
/// Catches: one host's DIMM named as the cause of a group's lease-server outage.
#[test]
fn an_alert_of_a_group_names_no_cause() {
    let mut enrollment = facts(&["d1", "d2", "d3"], vec![short("d1", "b2")]);
    for name in ["d1", "d2", "d3"] {
        enrollment
            .health
            .services
            .get_mut(&host(name))
            .expect("heard")
            .get_mut("js-agent")
            .expect("its agent")
            .restarts = None;
    }
    let alerts = derived(&enrollment);
    let group = alerts
        .iter()
        .find(|alert| alert.subject.kind == Kind::ServiceUnhealthy)
        .expect("the outage");
    assert_eq!(
        (
            group.subject.host.as_str(),
            group.said.likely_cause.as_str()
        ),
        ("", "")
    );
    assert!(
        alerts
            .iter()
            .all(|alert| alert.said.likely_cause.is_empty())
    );
}
