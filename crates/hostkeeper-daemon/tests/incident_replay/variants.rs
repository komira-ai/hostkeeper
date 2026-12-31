//! The variants of the incident (docs/design/host-health-alerts.md, section 8): the daemon's state
//! directory wiped, the coordinator restarted between the reboot and the first heartbeat, the
//! short memory reported after js-agent already went unhealthy, js-agent's health URL refusing
//! connections, and a host whose inventory holds no installed memory (`unconfirmed`). Each runs
//! the scripted host of [`super::host`] through the real daemon and coordinator, as the main
//! replay does, up to the coordinator's observation of the incident.

use hostkeeper_proto::hostkeeper::operator::v1 as op;
use op::AlertKind as Kind;
use op::AlertSeverity::{Critical, Warning};
use op::MaintenanceHostStep as Step;

use super::host::{AGENT, AT_0304, AT_0305, AT_0314, HOST, Incident, Setup};
use super::{ECC, SHORT, healthy, incident_alerts, incident_lines, incident_raised};
use crate::support_incident::{
    Seen, hardware_lines, raised, repair_runs, seen, seen_of, the_alert, the_repair_run,
};

/// The likely cause the service alerts of the whole incident name: the fault, the short memory
/// and the reboot.
fn names_every_cause(alert: &op::Alert) {
    for kind in [
        "hardware_fault: ",
        "capacity_regressed: ",
        "unexpected_reboot: ",
    ] {
        assert!(alert.likely_cause.contains(kind), "{kind} in {alert:?}");
    }
}

/// Proves: a daemon whose state directory was wiped at the crash (no state file, so no marker and
/// no high-water marks) still gives the whole incident: the coordinator, which holds the boot
/// before and the baseline, writes the reboot with no clean shutdown and the memory short (a
/// wiped daemon does not re-baseline a short host), the BMC's records reach the log, and the
/// alerts, their likely causes and the repair run are those of the main replay.
///
/// Catches: a host whose lost state file reads as a first start, so its short memory becomes the
/// baseline or its reboot is taken for a clean one.
#[test]
fn a_wiped_state_directory_still_gives_the_whole_incident() {
    let mut incident = Incident::new("incident-wiped", Setup::default());
    healthy(&mut incident);
    incident_raised(&mut incident, true, |_| {});
    let world = incident.world.clone();
    assert_eq!(hardware_lines(&world, HOST), incident_lines());
    assert_eq!(seen_of(&world, HOST), incident_alerts());
    names_every_cause(&the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT));
    let run = the_repair_run(&world);
    assert!(
        run.reason.contains(ECC) && run.reason.contains(SHORT),
        "{run:?}"
    );
}

/// Proves: a coordinator restarted after the host rebooted and before its first heartbeat (its
/// state, the hardware event log, the baselines and when services became unhealthy read again
/// from the files beside its state file) gives the whole incident: the boot before and the
/// baseline are the stored ones, so the reboot and the short memory are judged, and the alerts
/// and the repair run are those of the main replay, each raised once.
///
/// Catches: health facts kept only in a coordinator's memory, lost at its restart, so the reboot
/// reads as the host's first boot or the short memory as its baseline.
#[test]
fn a_coordinator_restarted_before_the_first_beat_gives_the_whole_incident() {
    let mut incident = Incident::new("incident-restart", Setup::default());
    healthy(&mut incident);
    incident_raised(&mut incident, false, |incident| incident.world.restart());
    let world = incident.world.clone();
    assert_eq!(hardware_lines(&world, HOST), incident_lines());
    assert_eq!(seen_of(&world, HOST), incident_alerts());
    assert_eq!(
        raised(&world, HOST),
        [
            "capacity_regressed",
            "hardware_fault",
            "service_crash_loop",
            "service_unhealthy",
            "unexpected_reboot"
        ]
    );
    names_every_cause(&the_alert(&world, HOST, Kind::ServiceUnhealthy, AGENT));
    let run = the_repair_run(&world);
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Waiting)]);
}

/// Proves: the likely-cause join does not depend on the order of the reports: while the new
/// boot's memory still reads whole and the BMC is unread, js-agent's two alerts are raised with
/// the reboot alone as their likely cause and no host is cordoned; once the memory reads short
/// and the BMC's records reach the log, the next observation names the fault, the short memory
/// and the reboot as their likely cause, and the fault and the memory cordon the host.
///
/// Catches: a cause joined only when it was raised before its effects, and a cordon or a cause
/// from a capacity not yet reported short.
#[test]
fn short_memory_reported_after_the_service_went_unhealthy_still_names_its_cause() {
    let mut incident = Incident::new("incident-late-memory", Setup::default());
    healthy(&mut incident);
    incident.crash(false);
    incident.memory_short(false);
    assert_eq!(incident.beat(AT_0304), None);
    incident.agent_looping(89);
    assert_eq!(incident.beat(AT_0305), None);
    incident.agent_looping(95);
    assert_eq!(incident.beat(AT_0314), None);
    let world = incident.world.clone();
    world.run_alerts_job();
    assert_eq!(
        seen_of(&world, HOST),
        [
            seen(
                Kind::UnexpectedReboot,
                Warning,
                "",
                "unexpected_reboot/boot-2"
            ),
            seen(Kind::ServiceUnhealthy, Warning, AGENT, ""),
            seen(Kind::ServiceCrashLoop, Critical, AGENT, ""),
        ]
    );
    let early = the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT);
    assert!(
        early.likely_cause.starts_with("unexpected_reboot: ") && !early.likely_cause.contains("; "),
        "{early:?}"
    );
    assert!(repair_runs(&world).is_empty(), "no host is cordoned");

    incident.memory_short(true);
    assert_eq!(
        incident.read_sel(AT_0314 + 60),
        3,
        "the BMC's three records"
    );
    assert_eq!(incident.beat(AT_0314 + 60), None);
    world.run_alerts_job();
    assert_eq!(seen_of(&world, HOST), incident_alerts());
    names_every_cause(&the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT));
    names_every_cause(&the_alert(&world, HOST, Kind::ServiceUnhealthy, AGENT));
    let run = the_repair_run(&world);
    assert!(
        run.reason.contains(ECC) && run.reason.contains(SHORT),
        "{run:?}"
    );
}

/// Proves: js-agent's health URL refusing connections while its unit restarts in a loop gives
/// `service_unhealthy` with the reason `unreachable` and no body, beside the crash loop, the
/// fault, the short memory and the reboot, each linked as in the main replay.
///
/// Catches: a refused health probe read as healthy, or as no word on the service, so its alert is
/// never raised.
#[test]
fn a_health_url_refusing_connections_is_unhealthy_unreachable() {
    let mut incident = Incident::new("incident-refusing", Setup::default());
    healthy(&mut incident);
    incident_raised(&mut incident, false, |incident| incident.agent_refusing(16));
    let world = incident.world.clone();
    assert_eq!(seen_of(&world, HOST), incident_alerts());
    let unhealthy = the_alert(&world, HOST, Kind::ServiceUnhealthy, AGENT);
    assert_eq!(
        unhealthy.message,
        format!("{HOST}: {AGENT} has been unhealthy for 10 minutes (unreachable)")
    );
    names_every_cause(&unhealthy);
}

/// Proves: a host whose inventory holds no installed memory has its capacity `unconfirmed`, so
/// its short memory is neither recorded nor alerted (no `capacity_regressed`), while the BMC's
/// fault, the reboot and js-agent's alerts are raised and linked, and the fault alone cordons
/// the host: one repair run whose reason names the fault and not the memory.
///
/// Catches: a capacity judged against a baseline nobody confirmed, and a cordon that waits for a
/// capacity finding the host cannot give.
#[test]
fn a_host_with_no_inventory_memory_is_cordoned_by_its_fault_alone() {
    let mut incident = Incident::new("incident-no-inventory", Setup { no_inventory: true });
    healthy(&mut incident);
    incident_raised(&mut incident, false, |_| {});
    let world = incident.world.clone();
    let expected: Vec<Seen> = incident_alerts()
        .into_iter()
        .filter(|one| one.kind != Kind::CapacityRegressed)
        .collect();
    assert_eq!(seen_of(&world, HOST), expected);
    let lines: Vec<String> = incident_lines()
        .into_iter()
        .filter(|line| !line.starts_with("baseline "))
        .collect();
    assert_eq!(hardware_lines(&world, HOST), lines);
    let looping = the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT);
    assert!(
        looping.likely_cause.contains("hardware_fault: "),
        "{looping:?}"
    );
    assert!(
        !looping.likely_cause.contains("capacity_regressed"),
        "{looping:?}"
    );
    let run = the_repair_run(&world);
    assert!(
        run.reason.contains(ECC) && !run.reason.contains(SHORT),
        "{run:?}"
    );
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Waiting)]);
}
