//! Host health (`host-health-v1`) through `crate::grpc::route` as the heartbeat listener serves
//! it, with no socket: the feature advertised and offered, the records of a health written to the
//! host's log and named in the answer, nothing kept for a daemon that did not announce it or a
//! coordinator that does not advertise it, a health over a bound dropped whole, and the incident of
//! 2026-11 (a DIMM lost across a reboot) judged from two boots' heartbeats, its job agent's crash
//! loop named with the short memory as its likely cause.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;
use tonic::Code;

use super::heartbeat::{beat, peer_of, proto_message, svc};
use super::hosts::{operator_call, world_over};
use super::operator::{AUDIT_UNIX, World};
use super::support::decode;
use super::targets::grpc;
use crate::audit_file::UnixClock;
use crate::enrollment::tests::support::{HostKey, Rig as EnrollmentRig, enrolled};
use crate::features::{FEATURES, GATED_FIELDS, OFFERED, offered};
use crate::host_health::FEATURE;
use crate::testutil::{OPERATOR, Rig, ops_of};

/// The path of `Hardware.Log`.
const LOG: &str = "/hostkeeper.operator.v1.Hardware/Log";

/// The incident host's health: its BMC's record of DIMM D1, its capacity and one source.
fn incident() -> agent::HostHealth {
    agent::HostHealth {
        events: vec![agent::HardwareEvent {
            event_id: "sel:01a4@1790000000".to_owned(),
            time_unix: 1_795_662_012,
            of_previous_boot: true,
            component: agent::HardwareComponent::Memory.into(),
            subject: "DIMM D1".to_owned(),
            severity: agent::HardwareSeverity::Critical.into(),
            state: agent::HardwareEventState::Event.into(),
            source: "sel".to_owned(),
            code: "memory_uncorrectable".to_owned(),
            message: "Uncorrectable ECC error on DIMM D1".to_owned(),
            raw: "01a4 | Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted".to_owned(),
            about: String::new(),
        }],
        baseline: Some(agent::Baseline {
            mem_total_kib: 251_543_660,
            cpus_present: 64,
            cpus_online: 64,
            ..agent::Baseline::default()
        }),
        boot_id: "b7c1".to_owned(),
        boot_unix: 1_795_662_060,
        clean_previous_shutdown: false,
        sources: vec![agent::SourceState {
            source: "sel".to_owned(),
            status: agent::SourceStatus::Ok.into(),
            reason: String::new(),
        }],
        filesystems: Vec::new(),
    }
}

/// Proves: the feature is advertised by this coordinator and offered to every agent that
/// announces features, with or without an SSH user CA, and `health_written` is the answer field
/// that waits on it.
///
/// Catches: `host-health-v1` read and not advertised, which no daemon would then be told to send,
/// or advertised without the field that names what was written.
#[test]
fn the_feature_is_advertised_and_offered_and_gates_the_answer_field() {
    assert_eq!(FEATURE, "host-health-v1");
    assert!(FEATURES.contains(&FEATURE));
    assert!(OFFERED.contains(&FEATURE));
    assert!(offered(FEATURE, true));
    assert!(offered(FEATURE, false));
    assert!(GATED_FIELDS.contains(&("health_written", FEATURE)));
}

/// A heartbeat that announces the feature and carries `health`.
fn with_health(health: Option<agent::HostHealth>) -> agent::HeartbeatRequest {
    let mut message = proto_message(&[svc("kbf", "1.0")]);
    message.features.push(FEATURE.to_owned());
    message.health = health;
    message
}

/// A coordinator over an enrollment that holds the host `s1`, the certificate it was issued, and
/// the enrollment's rig, which the caller keeps for as long as it beats: its files go with it.
fn enrolled_world(name: &str) -> (World, Vec<u8>, EnrollmentRig) {
    let enrollment = EnrollmentRig::new(&format!("{name}-enrollment"));
    let certificate = enrolled(&enrollment.enrollment, &HostKey::new(), "machine-1", "s1");
    (world_over(name, &enrollment), certificate, enrollment)
}

/// The answer to `message` from the host of `certificate`.
async fn answer(
    world: &World,
    certificate: &[u8],
    message: &agent::HeartbeatRequest,
) -> agent::HeartbeatResponse {
    let reply = beat(&world.coordinator, &peer_of(certificate), message).await;
    assert_eq!(reply.token(), (Code::Ok, ""));
    reply.decode()
}

/// Every record of the log, newest first, as `Hardware.Log` answers it.
async fn records(world: &World) -> Vec<proto::HardwareRecord> {
    let (code, said, body) = grpc(
        world,
        LOG,
        Some(OPERATOR),
        proto::HardwareLogRequest::default(),
    )
    .await;
    assert_eq!((code, said.as_str()), (Code::Ok, ""));
    decode::<proto::HardwareLogResponse>(&body.expect("an answer")).records
}

/// The host `s1`.
fn s1() -> HostId {
    "s1".parse().expect("a host id")
}

/// How many health reports the status counts as dropped.
fn dropped(world: &World) -> Option<u64> {
    let status = world.coordinator.status(Some(OPERATOR)).expect("status");
    status.extras_dropped.get("health").copied()
}

/// Proves: a gRPC heartbeat of a daemon that announces `host-health-v1` and carries the host's
/// health and a service's health reason, body and restarts is answered, not refused, with the
/// feature among its features and `health_written` naming exactly the event ids of its records;
/// `Hardware.Log` then holds those records, stamped with the host and the boot of the health; a
/// heartbeat that sends the same records again names them written again and logs each once.
///
/// Catches: a health refused or answered without the names of what was written (a daemon would
/// send its records for ever), names for records no log holds, and a repeat that doubles a record.
#[tokio::test]
async fn a_heartbeat_with_health_is_answered_with_the_records_it_wrote() {
    let (world, certificate, _enrollment) = enrolled_world("grpc-host-health-written");
    let mut sent = with_health(Some(incident()));
    let service = &mut sent.services[0];
    service.health_reason = Some("health_url_status".to_owned());
    service.health_body = Some("503 not placeable: memory short".to_owned());
    service.restarts = Some(agent::ServiceRestarts {
        count: 89,
        recent: 7,
        last_result: "exit-code".to_owned(),
        exit_status: Some(1),
    });

    let reply = answer(&world, &certificate, &sent).await;
    assert!(reply.features.iter().any(|name| name == FEATURE));
    assert_eq!(reply.health_written, ["sel:01a4@1790000000"]);
    let written = records(&world).await;
    assert_eq!(written.len(), 1);
    assert_eq!(
        (written[0].host_id.as_str(), written[0].boot_id.as_str()),
        ("s1", "b7c1")
    );
    assert_eq!(
        written[0]
            .event
            .as_ref()
            .map(|event| event.event_id.as_str()),
        Some("sel:01a4@1790000000")
    );

    let again = answer(&world, &certificate, &sent).await;
    assert_eq!(again.health_written, ["sel:01a4@1790000000"]);
    assert_eq!(records(&world).await.len(), 1);
    assert_eq!(
        world.coordinator.health.reports.last(&s1()),
        Some(incident())
    );
}

/// Proves: a daemon that does not announce the feature, though its heartbeat carries a health, is
/// offered it, and nothing of the health is written, named or kept; and a coordinator that does not
/// advertise the feature answers a heartbeat that announces it and carries a health the same: no
/// `health_written`, no record, no report.
///
/// Catches: a coordinator that keeps what a daemon did not agree to send, and one that answers
/// `health_written` for a feature it does not advertise.
#[tokio::test]
async fn nothing_is_kept_for_a_daemon_that_did_not_announce_it_or_a_coordinator_that_does_not_advertise_it()
 {
    let (world, certificate, _enrollment) = enrolled_world("grpc-host-health-unannounced");
    let mut plain = with_health(Some(incident()));
    plain.features.retain(|name| name != FEATURE);
    let reply = answer(&world, &certificate, &plain).await;
    assert!(reply.features.iter().any(|name| name == FEATURE));
    assert_eq!(reply.health_written, Vec::<String>::new());
    assert_eq!(records(&world).await, []);
    assert_eq!(world.coordinator.health.reports.last(&s1()), None);

    let enrollment = EnrollmentRig::new("grpc-host-health-unadvertised-enrollment");
    let certificate = enrolled(&enrollment.enrollment, &HostKey::new(), "machine-1", "s1");
    let rig = Rig::new("grpc-host-health-unadvertised");
    let others: Vec<&str> = FEATURES
        .iter()
        .copied()
        .filter(|name| *name != FEATURE)
        .collect();
    let started = Rig::start(&rig.dir, &rig.clock)
        .with_enrollment(Arc::clone(&enrollment.enrollment))
        .with_features(&others);
    let world = World::over(rig, started);
    let reply = answer(&world, &certificate, &with_health(Some(incident()))).await;
    assert!(!reply.features.iter().any(|name| name == FEATURE));
    assert_eq!(reply.health_written, Vec::<String>::new());
    assert_eq!(records(&world).await, []);
    assert_eq!(world.coordinator.health.reports.last(&s1()), None);
}

/// Proves: a health over a bound (seven records, one over the six a heartbeat carries) is dropped
/// whole: the heartbeat is still answered, no record is written or named, no report is kept, and
/// the status counts it as the dropped fact `health`.
///
/// Catches: a health that refuses the heartbeat, one cut to its bounds, and a refused health that
/// goes uncounted.
#[tokio::test]
async fn a_health_over_a_bound_is_dropped_whole_and_counted() {
    let (world, certificate, _enrollment) = enrolled_world("grpc-host-health-bound");
    let mut health = incident();
    health.events = (0..7)
        .map(|n| agent::HardwareEvent {
            event_id: format!("sel:{n:02}"),
            ..health.events[0].clone()
        })
        .collect();
    assert_eq!(dropped(&world), None);
    let reply = answer(&world, &certificate, &with_health(Some(health))).await;
    assert_eq!(reply.health_written, Vec::<String>::new());
    assert_eq!(dropped(&world), Some(1));
    assert_eq!(records(&world).await, []);
    assert_eq!(world.coordinator.health.reports.last(&s1()), None);
}

/// A world over `enrollment` whose Unix time is `unix`, so that a test moves the time between two
/// boots' heartbeats.
fn world_at(name: &str, enrollment: &EnrollmentRig, unix: &Arc<AtomicU64>) -> World {
    let rig = Rig::new(name);
    let now = Arc::clone(unix);
    let clock: UnixClock = Arc::new(move || now.load(Ordering::SeqCst));
    let started = Rig::start(&rig.dir, &rig.clock)
        .with_enrollment(Arc::clone(&enrollment.enrollment))
        .with_ops(ops_of(&rig.dir).with_unix(clock));
    World::raw(rig, started)
}

/// A health of the boot `boot` that reports `mem_kib` of memory and 64 CPUs, with no record.
fn capacity_of(boot: &str, mem_kib: u64) -> agent::HostHealth {
    agent::HostHealth {
        events: Vec::new(),
        baseline: Some(agent::Baseline {
            mem_total_kib: mem_kib,
            cpus_present: 64,
            cpus_online: 64,
            ..agent::Baseline::default()
        }),
        boot_id: boot.to_owned(),
        boot_unix: AUDIT_UNIX - 1_000,
        clean_previous_shutdown: true,
        ..agent::HostHealth::default()
    }
}

/// Proves: the incident end to end over gRPC: a host confirmed by its inventory's installed memory
/// (16 modules of 16 GiB) that beats 268320876 kB and then, in a new boot, 251543660 kB, is judged
/// once the new boot's reports are two minutes apart, not before: one `capacity_short` record of
/// memory, naming the 16 GiB, is in its log, and further heartbeats of the same short boot add
/// none.
///
/// Catches: the lost DIMM passing as a healthy boot, an alert on the first report of a boot, and
/// the shortage logged at every heartbeat.
#[tokio::test]
async fn the_incident_is_one_capacity_short_record_naming_16_gib() {
    let enrollment = EnrollmentRig::new("grpc-host-health-incident-enrollment");
    let certificate = enrolled(&enrollment.enrollment, &HostKey::new(), "machine-1", "s1");
    let unix = Arc::new(AtomicU64::new(AUDIT_UNIX));
    let world = world_at("grpc-host-health-incident", &enrollment, &unix);
    world
        .coordinator
        .set_installed_memory("s1", 256 << 30, 16)
        .expect("the installed memory");

    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b1", 268_320_876))),
    )
    .await;
    unix.store(AUDIT_UNIX + 3_600, Ordering::SeqCst);
    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b2", 251_543_660))),
    )
    .await;
    assert_eq!(records(&world).await, []);

    unix.store(AUDIT_UNIX + 3_720, Ordering::SeqCst);
    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b2", 251_543_660))),
    )
    .await;
    let written = records(&world).await;
    assert_eq!(written.len(), 1);
    let event = written[0].event.as_ref().expect("an event");
    assert_eq!(written[0].host_id, "s1");
    assert_eq!(
        (
            event.component,
            event.state,
            event.code.as_str(),
            event.source.as_str()
        ),
        (
            agent::HardwareComponent::Memory as i32,
            agent::HardwareEventState::Asserted as i32,
            "capacity_short",
            "baseline"
        )
    );
    assert!(event.message.contains("16 GiB"), "{}", event.message);

    unix.store(AUDIT_UNIX + 3_750, Ordering::SeqCst);
    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b2", 251_543_660))),
    )
    .await;
    assert_eq!(records(&world).await.len(), 1);
}

/// Proves: `Hosts.Retire` forgets the last health the host sent.
///
/// Catches: a retired host's report kept, which would be shown for a host that is gone.
#[tokio::test]
async fn retiring_a_host_forgets_its_last_health() {
    let (world, certificate, _enrollment) = enrolled_world("grpc-host-health-retire");
    answer(&world, &certificate, &with_health(Some(incident()))).await;
    assert_eq!(
        world.coordinator.health.reports.last(&s1()),
        Some(incident())
    );
    let (code, said, _) = operator_call::<proto::RetireResponse>(
        &world,
        "/hostkeeper.operator.v1.Hosts/Retire",
        proto::RetireRequest {
            node_id: "s1".to_owned(),
            reason: "board failed".to_owned(),
        },
    )
    .await;
    assert_eq!((code, said.as_str()), (Code::Ok, ""));
    assert_eq!(world.coordinator.health.reports.last(&s1()), None);
    assert_eq!(
        world.coordinator.service_health.reports.all(),
        Default::default()
    );
}

/// A heartbeat of the boot `boot` reporting `mem_kib` of memory, whose service `kbf` is the
/// incident's job agent: unhealthy, its health URL answering `503 not placeable`, its units
/// restarted 89 times, 7 of them in the last 10 minutes.
fn looping_in(boot: &str, mem_kib: u64) -> agent::HeartbeatRequest {
    let mut message = with_health(Some(capacity_of(boot, mem_kib)));
    let service = &mut message.services[0];
    service.health = agent::Health::Unhealthy as i32;
    service.health_reason = Some("health_url_status".to_owned());
    service.health_body = Some("503 not placeable: memory short".to_owned());
    service.restarts = Some(agent::ServiceRestarts {
        count: 89,
        recent: 7,
        last_result: "exit-code".to_owned(),
        exit_status: Some(1),
    });
    message
}

/// Each alert of `world` now of a kind of `kinds`: its kind, service and likely cause.
fn alerts_of(world: &World, kinds: &[proto::AlertKind]) -> Vec<(proto::AlertKind, String, String)> {
    world
        .coordinator
        .list_alerts(
            &crate::marks_support::operator(),
            proto::ListAlertsRequest {},
        )
        .expect("listed")
        .alerts
        .into_iter()
        .filter(|alert| kinds.contains(&alert.kind()))
        .map(|alert| (alert.kind(), alert.service, alert.likely_cause))
        .collect()
}

/// Proves: the incident end to end over gRPC: the job agent crash-looping and unhealthy in the
/// boot the host came up 16 GiB short in is raised at once as `service_crash_loop` and, ten
/// minutes after its first unhealthy heartbeat, as `service_unhealthy`, each with the short memory
/// as its likely cause, which names them in turn; an observation journals both in the host's log
/// as `alert_raised` records; and once the agent is healthy again the two alerts end and the
/// observation journals their `alert_cleared` records.
///
/// Catches: the service facts of the gRPC heartbeat never reaching the alerts (the incident's loop
/// raised nothing), the cause not joined across the two heartbeats, and service alerts that are
/// neither journaled nor cleared.
#[tokio::test]
async fn the_incidents_crash_loop_names_the_short_memory_as_its_likely_cause() {
    let enrollment = EnrollmentRig::new("grpc-host-health-loop-enrollment");
    let certificate = enrolled(&enrollment.enrollment, &HostKey::new(), "machine-1", "s1");
    let unix = Arc::new(AtomicU64::new(AUDIT_UNIX));
    let world = world_at("grpc-host-health-loop", &enrollment, &unix);
    world
        .coordinator
        .set_installed_memory("s1", 256 << 30, 16)
        .expect("the installed memory");
    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b1", 268_320_876))),
    )
    .await;
    unix.store(AUDIT_UNIX + 3_600, Ordering::SeqCst);
    answer(&world, &certificate, &looping_in("b2", 251_543_660)).await;
    let kinds = [
        proto::AlertKind::CapacityRegressed,
        proto::AlertKind::ServiceUnhealthy,
        proto::AlertKind::ServiceCrashLoop,
    ];
    assert_eq!(
        alerts_of(&world, &kinds),
        vec![(
            proto::AlertKind::ServiceCrashLoop,
            "kbf".to_owned(),
            String::new()
        )]
    );

    unix.store(AUDIT_UNIX + 4_200, Ordering::SeqCst);
    answer(&world, &certificate, &looping_in("b2", 251_543_660)).await;
    let listed = alerts_of(&world, &kinds);
    let causes: Vec<(proto::AlertKind, &str)> = listed
        .iter()
        .map(|(kind, _, cause)| (*kind, cause.as_str()))
        .collect();
    assert_eq!(
        causes[0],
        (
            proto::AlertKind::CapacityRegressed,
            "likely cause of service_unhealthy of kbf, service_crash_loop of kbf"
        )
    );
    assert_eq!(
        causes[1..]
            .iter()
            .map(|(kind, _)| *kind)
            .collect::<Vec<_>>(),
        [
            proto::AlertKind::ServiceUnhealthy,
            proto::AlertKind::ServiceCrashLoop
        ]
    );
    for (_, cause) in &causes[1..] {
        assert!(
            cause.starts_with("capacity_regressed: s1: ") && cause.contains("16 GiB"),
            "{cause}"
        );
    }

    world.coordinator.observe_alerts().expect("observed");
    let codes = |records: &[proto::HardwareRecord]| -> Vec<String> {
        records
            .iter()
            .filter_map(|record| record.event.as_ref())
            .filter(|event| event.message.starts_with("service_"))
            .map(|event| {
                format!(
                    "{} {}",
                    event.code,
                    event.message.split(':').next().unwrap_or("")
                )
            })
            .collect()
    };
    let mut raised = codes(&records(&world).await);
    raised.sort();
    assert_eq!(
        raised,
        [
            "alert_raised service_crash_loop",
            "alert_raised service_unhealthy"
        ]
    );

    unix.store(AUDIT_UNIX + 4_215, Ordering::SeqCst);
    answer(
        &world,
        &certificate,
        &with_health(Some(capacity_of("b2", 251_543_660))),
    )
    .await;
    world.coordinator.observe_alerts().expect("observed");
    assert_eq!(alerts_of(&world, &kinds[1..]), Vec::new());
    let mut journaled = codes(&records(&world).await);
    journaled.sort();
    assert_eq!(
        journaled,
        [
            "alert_cleared service_crash_loop",
            "alert_cleared service_unhealthy",
            "alert_raised service_crash_loop",
            "alert_raised service_unhealthy"
        ]
    );
}
