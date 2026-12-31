//! The incident of docs/design/host-health-alerts.md section 1, replayed end to end (section 8,
//! "The incident, end to end"): a Linux build host reboots at 03:01Z after its BMC recorded an
//! uncorrectable memory error on `DIMM D1`, comes up 16 GiB short with that slot empty, and its
//! job agent's unit restarts in a loop while the agent's health URL answers `503 not placeable`.
//!
//! On the host, the real daemon, its heartbeat loop and its health keeper, over the scripted host
//! of [`host`]: the keeper's state file and clean-shutdown marker, the capacity read from the
//! host's files, the BMC's event log read by the real reader through a fake BMC, the service
//! observed through the rig's fake service manager and health client. On the other side, the real
//! coordinator of `support_e2e`, through its router, keeping its hosts' health in the files beside
//! its state, on a clock the test moves. Between them, the gRPC heartbeat as the daemon sends it,
//! its host health, its services' health reasons, bodies and restarts, and the records the
//! coordinator wrote.
//!
//! The replay shows what section 1 says the host's page reads: the hardware fault of the BMC's
//! record, the memory short of the baseline, the unexpected reboot, js-agent's crash loop and
//! unhealthy health with the fault as their likely cause; the host cordoned for repair (its
//! services drained, the turn held); the console's banner over the alerts as the gateway answers
//! them (`crates/hostkeeper-ui-tests/tests/fixtures/incident_alerts.json`, which the console's
//! banner test renders); the operator acknowledging and putting the host back, each with notes;
//! then, with the module replaced, every alert ended and the log holding every step. Its variants
//! (section 8) are in [`variants`]; the Mac's incident is `incident_replay_mac.rs`.
//!
//! Linux only: the host is a Linux host (its capacity is read from `/proc` and `/sys`, its BMC
//! over `/dev/ipmi0`), and the daemon names the build's platform in its heartbeats.
#![cfg(target_os = "linux")]

mod support;
mod support_e2e;
mod support_incident;
mod support_linux;
mod support_maintain;

#[path = "incident_replay/host.rs"]
mod host;
#[path = "incident_replay/variants.rs"]
mod variants;

use hostkeeper_proto::hostkeeper::agent::v1 as pb;
use hostkeeper_proto::hostkeeper::operator::v1 as op;
use op::AlertKind as Kind;
use op::AlertSeverity::{Critical, Warning};
use op::MaintenanceHostStep as Step;
use serde_json::Value;

use host::{
    AGENT, AT_0304, AT_0305, AT_0309, AT_0314, BOOT_3_UNIX, HOST, Incident, NOT_PLACEABLE, Setup,
};
use support_incident::{
    Seen, acknowledge, alerts_json, at, hardware_lines, notes, put_back, raised, seen, seen_of,
    standing, the_alert, the_repair_run,
};
use support_linux::{SERVICE, first_offer};

/// The alerts of the host on the console's banner, as the gateway answers `Alerts.List` once the
/// incident is raised: the fixture the console's banner test renders.
const INCIDENT_ALERTS: &str =
    include_str!("../../hostkeeper-ui-tests/tests/fixtures/incident_alerts.json");

/// The finding of the BMC's record, and of the memory short of the baseline.
pub const ECC: &str = "memory_uncorrectable/DIMM D1";
pub const SHORT: &str = "capacity_short/DIMM D1";

/// What the operator writes when acknowledging the fault, and when putting the host back.
const ACK_NOTES: &str = "DIMM D1 failed; replacement ordered";
const PUT_BACK_NOTES: &str = "replaced DIMM D1; memtest clean";

/// The alerts the incident raises on `host-a` (section 1), sorted.
pub fn incident_alerts() -> Vec<Seen> {
    vec![
        seen(Kind::HardwareFault, Critical, "", ECC),
        seen(Kind::CapacityRegressed, Warning, "", SHORT),
        seen(
            Kind::UnexpectedReboot,
            Warning,
            "",
            "unexpected_reboot/boot-2",
        ),
        seen(Kind::ServiceUnhealthy, Warning, AGENT, ""),
        seen(Kind::ServiceCrashLoop, Critical, AGENT, ""),
    ]
}

/// What the host's log holds of the hardware (the records of the BMC, the baseline and the
/// shutdown, not the coordinator's journal of alerts nor the notes) once the incident is read:
/// the BMC's uncorrectable error of `DIMM D1`, its two corrected errors of the hour as one record
/// and its boot entry, the memory short with `DIMM D1` empty, and the reboot with no clean
/// shutdown.
pub fn incident_lines() -> Vec<String> {
    [
        "baseline capacity_short asserted DIMM D1",
        "sel memory_corrected event DIMM D1",
        "sel memory_uncorrectable event DIMM D1",
        "sel system_boot event System Boot Initiated #0x73",
        "shutdown unexpected_reboot event host",
    ]
    .iter()
    .map(|line| (*line).to_owned())
    .collect()
}

/// The healthy host: three heartbeats (the first learns that the coordinator reads the host's
/// health and maintenance, the second carries them), the BMC read with nothing in it, then, two
/// minutes on, a heartbeat whose capacity the coordinator judges whole. Nothing is ordered and no
/// alert stands.
pub fn healthy(incident: &mut Incident) {
    let start = incident.world.unix();
    assert_eq!(incident.read_sel(start), 0, "the SEL holds nothing");
    for second in [0, 15, 30, 150] {
        assert_eq!(incident.beat(start + second), None);
    }
    incident.world.run_alerts_job();
    assert_eq!(seen_of(&incident.world, HOST), Vec::<Seen>::new());
    assert_eq!(hardware_lines(&incident.world, HOST), Vec::<String>::new());
}

/// The incident from the crash (`wiped`: with the keeper's state lost, [`Incident::crash`]) to the
/// coordinator's observation at 03:14Z: `between` done once the new daemon started, the first
/// heartbeat at 03:04Z (js-agent restarted 80 times, unhealthy), the second at 03:05Z (89 times,
/// the health of the new boot), the BMC read and the third at 03:09Z (the capacity judged), the
/// fourth at 03:14Z (95 times), then the coordinator's job of the alerts. No heartbeat is answered
/// with an order before that job.
pub fn incident_raised(incident: &mut Incident, wiped: bool, between: impl FnOnce(&mut Incident)) {
    incident.crash(wiped);
    between(incident);
    assert_eq!(incident.beat(AT_0304), None);
    incident.agent_looping(89);
    assert_eq!(incident.beat(AT_0305), None);
    assert_eq!(incident.read_sel(AT_0309), 3, "the BMC's three records");
    assert_eq!(incident.beat(AT_0309), None);
    incident.agent_looping(95);
    assert_eq!(incident.beat(AT_0314), None);
    incident.world.run_alerts_job();
}

/// The incident's alerts as the gateway answers them, of `host-a` and of the kinds a host's health
/// raises.
fn banner_input(json: &Value) -> Value {
    let kinds = [
        "ALERT_KIND_HARDWARE_FAULT",
        "ALERT_KIND_CAPACITY_REGRESSED",
        "ALERT_KIND_UNEXPECTED_REBOOT",
        "ALERT_KIND_SERVICE_UNHEALTHY",
        "ALERT_KIND_SERVICE_CRASH_LOOP",
    ];
    let alerts: Vec<Value> = json["alerts"]
        .as_array()
        .expect("a list of alerts")
        .iter()
        .filter(|alert| alert["hostId"] == HOST && kinds.iter().any(|kind| alert["kind"] == *kind))
        .cloned()
        .collect();
    serde_json::json!({ "alerts": alerts })
}

/// Proves: the incident of section 1, from the host's healthy beats to its put back, through the
/// real daemon and the real coordinator:
///
/// - raised: from the heartbeats of the boot after the crash, the host's log holds the BMC's
///   uncorrectable error of `DIMM D1` (critical, of the boot before), its corrected errors and
///   boot entry, the memory 16 GiB short with `DIMM D1` empty, and the reboot with no clean
///   shutdown; the coordinator's observation raises `hardware_fault` (critical),
///   `capacity_regressed` (warning), `unexpected_reboot`, `service_unhealthy` of js-agent with its
///   health reason and body, and `service_crash_loop` of js-agent (critical), each journaled
///   `alert_raised`; the two service alerts name the fault, the short memory and the reboot as
///   their likely cause, which name them in turn;
/// - the banner: the gateway's answer of those alerts is the console's fixture;
/// - cordoned: one repair run, by the coordinator, waits for the host; the next heartbeat orders
///   its turn, which drains `alpha` and js-agent and nothing else and holds the host
///   `held_for_repair`; js-agent's unhealthy alert and the reboot are then out of the alerts
///   (a host in its turn), the fault, the memory and the crash loop stand, and
///   `maintenance_halted` says it is held;
/// - acknowledged: with no notes the acknowledgement is refused `notes_required`, of a finding the
///   host has not `unknown_alert`, and with notes the fault stands acknowledged;
/// - put back: the module replaced and the host booted whole, a put back with no notes is refused
///   `notes_required`; with notes the host's next heartbeat is ordered the put back, js-agent and
///   `alpha` resume in reverse, and the turn ends done;
/// - cleared: the capacity judged whole again ends the memory's assertion; the next observation
///   ends every alert but the fault and the reboot (the fault, of a new boot, no longer
///   acknowledged), which end once their records are past their windows of a week and a day;
///   every alert raised is journaled cleared, and the log holds the hardware records, the
///   restored memory, and the coordinator's two repair notes, the acknowledgement and the put
///   back, in that order.
///
/// Catches: any stage of the incident not reaching the next through the real wire (a record the
/// heartbeat drops, a service's restarts or body not sent, a capacity not judged after the
/// reboot, a fault not cordoning, a repair turn that runs a hook step or is not held, a put back
/// that does not resume), a likely cause not joined, an acknowledgement or put back taken without
/// notes, and an alert or a log record that outlives the repair or is missing from the history.
#[test]
fn the_incident_is_raised_cordoned_acknowledged_and_put_back_with_notes() {
    let mut incident = Incident::new("incident-linux", Setup::default());
    healthy(&mut incident);
    incident_raised(&mut incident, false, |_| {});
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
    let unhealthy = the_alert(&world, HOST, Kind::ServiceUnhealthy, AGENT);
    assert_eq!(
        unhealthy.message,
        format!(
            "{HOST}: {AGENT} has been unhealthy for 10 minutes (status_non_2xx): \
             \"{NOT_PLACEABLE}\""
        )
    );
    let looping = the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT);
    assert_eq!(
        looping.message,
        format!(
            "{HOST}: {AGENT} restarted 15 times in the last 10 minutes (95 in all; last result \
             exit-code, exit status 1)"
        )
    );
    for effect in [&unhealthy, &looping] {
        assert!(
            effect
                .likely_cause
                .starts_with("hardware_fault: host-a: Uncorrectable ECC error on DIMM D1; "),
            "{effect:?}"
        );
        assert!(
            effect
                .likely_cause
                .contains("capacity_regressed: host-a: Memory 16 GiB short"),
            "{effect:?}"
        );
    }
    let fault = the_alert(&world, HOST, Kind::HardwareFault, "");
    assert_eq!(fault.message, "host-a: Uncorrectable ECC error on DIMM D1");
    assert_eq!(fault.events, ["sel:01a4@1790000000"]);
    assert_eq!(
        fault.likely_cause,
        "likely cause of service_unhealthy of js-agent, service_crash_loop of js-agent"
    );

    let gateway = banner_input(&alerts_json(&world));
    let fixture: Value = serde_json::from_str(INCIDENT_ALERTS).expect("the fixture is JSON");
    assert_eq!(
        serde_json::to_string_pretty(&gateway).expect("JSON"),
        serde_json::to_string_pretty(&fixture).expect("JSON"),
        "the console's fixture is not what the gateway answers"
    );

    let run = the_repair_run(&world);
    assert_eq!(run.by_name, "coordinator");
    assert_eq!(run.host_ids, [HOST]);
    assert!(run.reason.starts_with("repair: "), "{run:?}");
    assert!(
        run.reason.contains(ECC) && run.reason.contains(SHORT),
        "{run:?}"
    );
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Waiting)]);
    assert_eq!(
        notes(&world, HOST),
        [
            "coordinator coordinator repair",
            "coordinator coordinator repair"
        ]
    );

    let order = first_offer(&run.id, &[pb::MaintenanceKind::Repair]);
    assert_eq!(incident.beat(AT_0314 + 60), Some(order.clone()));
    assert_eq!(incident.beat(AT_0314 + 120), None);
    assert_eq!(
        incident.node.machine.effects(),
        [format!("drain {SERVICE}"), format!("drain {AGENT}")]
    );
    assert!(incident.node.machine.cordoned(), "the host is drained");
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Halted)]);
    let held = &world.hosts(&run.id)[0];
    assert!(held.reason.contains("held_for_repair"), "{held:?}");
    world.run_alerts_job();
    let kinds: Vec<Kind> = seen_of(&world, HOST).iter().map(|one| one.kind).collect();
    assert_eq!(
        kinds,
        [
            Kind::MaintenanceHalted,
            Kind::HardwareFault,
            Kind::CapacityRegressed,
            Kind::ServiceCrashLoop
        ]
    );

    at(&world, AT_0314 + 360);
    assert_eq!(
        acknowledge(&world, HOST, ECC, " "),
        Err("notes_required".to_owned())
    );
    assert_eq!(
        acknowledge(&world, HOST, "memory_uncorrectable/DIMM D2", ACK_NOTES),
        Err("unknown_alert".to_owned())
    );
    assert_eq!(acknowledge(&world, HOST, ECC, ACK_NOTES), Ok(()));
    assert!(the_alert(&world, HOST, Kind::HardwareFault, "").acknowledged);

    incident.repaired();
    assert_eq!(incident.beat(BOOT_3_UNIX + 60), None);
    assert_eq!(incident.beat(BOOT_3_UNIX + 120), None);
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Halted)]);
    at(&world, BOOT_3_UNIX + 180);
    assert_eq!(
        put_back(&world, &run.id, HOST, ""),
        Err("notes_required".to_owned())
    );
    assert_eq!(put_back(&world, &run.id, HOST, PUT_BACK_NOTES), Ok(()));
    let resumed = incident
        .beat(BOOT_3_UNIX + 240)
        .expect("the put back is ordered");
    assert_eq!(
        (resumed.id.as_str(), resumed.action, resumed.order_try),
        (order.id.as_str(), pb::MaintainAction::PutBack, 2)
    );
    assert_eq!(incident.beat(BOOT_3_UNIX + 300), None);
    assert_eq!(
        incident.node.machine.effects()[2..],
        [format!("resume {AGENT}"), format!("resume {SERVICE}")]
    );
    assert!(
        !incident.node.machine.cordoned(),
        "the host is back in service"
    );
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Done)]);

    assert_eq!(incident.beat(BOOT_3_UNIX + 420), None);
    world.run_alerts_job();
    let left: Vec<Seen> = seen_of(&world, HOST)
        .into_iter()
        .filter(|one| one.kind != Kind::UnexpectedReboot)
        .collect();
    assert_eq!(left, [seen(Kind::HardwareFault, Critical, "", ECC)]);

    let week = 7 * 24 * 3600;
    assert_eq!(incident.beat(BOOT_3_UNIX + 420 + week + 3600), None);
    world.run_alerts_job();
    assert_eq!(seen_of(&world, HOST), Vec::<Seen>::new());
    assert_eq!(standing(&world, HOST), Vec::<String>::new());
    let mut restored = incident_lines();
    restored.insert(1, "baseline capacity_short deasserted DIMM D1".to_owned());
    assert_eq!(hardware_lines(&world, HOST), restored);
    let journaled = raised(&world, HOST);
    for kind in [
        "capacity_regressed",
        "hardware_fault",
        "maintenance_halted",
        "service_crash_loop",
        "service_unhealthy",
        "unexpected_reboot",
    ] {
        assert!(
            journaled.iter().any(|one| one == kind),
            "{kind} in {journaled:?}"
        );
    }
    assert_eq!(
        notes(&world, HOST),
        [
            "coordinator coordinator repair",
            "coordinator coordinator repair",
            "operator operator acknowledge",
            "operator operator put_back"
        ]
    );
}
