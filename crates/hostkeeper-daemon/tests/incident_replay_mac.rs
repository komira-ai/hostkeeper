//! The incident of docs/design/host-health-alerts.md section 1 as a Mac gives it, replayed end to
//! end (section 8): a Mac build host restarts after a kernel panic its report classes as a
//! hardware fault (an SError), comes up with 16 GiB of its 32 GiB, and its job agent restarts in
//! a loop while the agent's health URL answers `503 not placeable`. A Mac reads no memory errors
//! and has no BMC (decision 5, section 3.2): its fault is the panic, read from its diagnostic
//! reports, and its short memory is `hw.memsize` against the baseline.
//!
//! On the Mac, the real daemon and its heartbeat loop over the fake Mac of `support_mac`, its
//! health keeper's state file in a scratch directory, the real panic source over a scratch
//! directory of diagnostic reports (empty, then holding `tests/fixtures/mac_health/serror.panic`),
//! and the real capacity source over fake `sysctl` and `system_profiler` answers; js-agent
//! observed through the rig's fake service manager and health client. A Mac's daemon counts a
//! job's restarts in its keeper's `runs` ring; a build for another platform counts them in memory
//! over the same answers, and both give the heartbeat the same restarts. On the other side, the
//! real coordinator of `support_e2e`, keeping its hosts' health in files beside its state, on a
//! clock the test moves.

mod support;
mod support_e2e;
mod support_incident;
mod support_mac;
mod support_maintain;

use std::fs;
use std::path::Path;
use std::sync::Arc;

use hostkeeper_daemon::hardware_sources::poll;
use hostkeeper_daemon::host_health::{BootFacts, HealthKeeper};
use hostkeeper_daemon::mac_capacity::{CAPACITY_SYSCTL_ARGS, PROFILER_ARGS};
use hostkeeper_daemon::mac_health::{CapacitySource, HostReportDir, PanicSource};
use hostkeeper_daemon::shutdown_probe::{GoingDown, ShutdownProbe};
use hostkeeper_launchd::{FakeLaunchctl, LaunchctlOutput};
use hostkeeper_link::testing::{FakeClock as LinkClock, RecordingLog};
use hostkeeper_observe::{ActiveState, UnitRestarts, UnitState};
use hostkeeper_proto::hostkeeper::agent::v1 as pb;
use hostkeeper_proto::hostkeeper::operator::v1 as op;
use op::AlertKind as Kind;
use op::AlertSeverity::{Critical, Warning};
use op::MaintenanceHostStep as Step;

use support::{Scratch, manifest_with};
use support_e2e::{World, one_at_a_time};
use support_incident::{
    Seen, acknowledge, at, hardware_lines, install_memory, notes, put_back, seen, seen_of,
    standing, the_alert, the_repair_run,
};
use support_mac::{Mac, Node, SERVICE, first_offer};

const HOST: &str = "mac-a";
const GROUP: &str = "mac-builders";
const AGENT: &str = "js-agent";
const AGENT_UNIT: &str = "js-agent-crun.service";
const AGENT_URL: &str = "http://127.0.0.1:9302/healthz";
const NOT_PLACEABLE: &str = "503 not placeable: memory differs from the host's registration";

/// `hw.memsize` before and after, and what the inventory holds.
const WHOLE: &str = "34359738368\n12\n12\n";
const SHORT: &str = "17179869184\n12\n12\n";
const INSTALLED_BYTES: u64 = 32 << 30;

/// The boots: the healthy one, the one two minutes after the panic (the report's panic is at
/// 03:00Z, 1795143600, inside the cause window before it), and the one after the repair.
const BOOT_1_UNIX: u64 = 1_795_000_000;
const BOOT_2_UNIX: u64 = 1_795_143_720;
const BOOT_3_UNIX: u64 = 1_795_190_000;
const HEALTHY_UNIX: u64 = 1_795_100_000;

/// The findings of the panic and of the short memory.
const PANIC: &str = "panic_hardware/board";
const MEMORY: &str = "capacity_short/memory";

/// The host's shutdown, as the Mac's daemon is told at an orderly stop: the Mac is going down.
struct GoingDownNow;

impl ShutdownProbe for GoingDownNow {
    fn going_down(&self) -> GoingDown {
        GoingDown::Yes("the Mac shuts down".to_owned())
    }
}

fn args(list: &[&str]) -> Vec<String> {
    list.iter().map(|one| (*one).to_owned()).collect()
}

/// The Mac's programs and files, and the daemon's sources over them in the boot running now.
struct MacHost {
    world: Arc<World>,
    node: Node,
    health_dir: Scratch,
    reports: Scratch,
    sysctl: FakeLaunchctl,
    profiler: FakeLaunchctl,
    panics: PanicSource,
    capacity: CapacitySource,
}

/// The keeper over `dir` in the boot `boot`, begun at `boot_unix`.
fn keeper(dir: &Path, boot: &str, boot_unix: u64) -> Arc<HealthKeeper> {
    Arc::new(HealthKeeper::open(
        dir,
        BootFacts {
            boot_id: Some(boot.to_owned()),
            boot_unix,
            machine_id: "machine-mac-a".to_owned(),
        },
        Box::new(GoingDownNow),
        Arc::new(RecordingLog::default()),
    ))
}

impl MacHost {
    /// `mac-a` of `mac-builders`, its 32 GiB in the inventory (one package), its daemon started
    /// in `boot-1`, whole, with no diagnostic report, js-agent healthy.
    fn new(test: &str) -> MacHost {
        let world = World::with_health_files(test, HEALTHY_UNIX);
        world.group(GROUP, &[HOST], one_at_a_time());
        install_memory(&world, HOST, INSTALLED_BYTES, 1);
        let health_dir = Scratch::new(&format!("{test}-health"));
        let reports = Scratch::new(&format!("{test}-reports"));
        let sysctl = FakeLaunchctl::new();
        sysctl.always(
            &args(&CAPACITY_SYSCTL_ARGS),
            Ok(LaunchctlOutput::success(WHOLE)),
        );
        let profiler = FakeLaunchctl::new();
        profiler.always(
            &args(&PROFILER_ARGS),
            Ok(LaunchctlOutput::success(include_str!(
                "fixtures/mac_health/system-profiler.json"
            ))),
        );
        let health = keeper(health_dir.path(), "boot-1", BOOT_1_UNIX);
        let node =
            Node::mac_reporting(&world, test, HOST, GROUP, Mac::up_to_date(), health.clone());
        let text = manifest_with(AGENT, "1.0.0", "drain = \"drain\"\nresume = \"resume\"")
            + &format!("\n[units]\nrun = [\"{AGENT_UNIT}\"]\n\n[health]\nurl = \"{AGENT_URL}\"\n");
        node.rig.add_with(AGENT, "1.0.0", &text);
        node.rig.store.link(AGENT, "current", "1.0.0");
        let panics = PanicSource::new(health.clone(), Box::new(HostReportDir::at(reports.path())));
        let capacity =
            CapacitySource::new(health, Box::new(sysctl.clone()), Box::new(profiler.clone()));
        let mac = MacHost {
            world,
            node,
            health_dir,
            reports,
            sysctl,
            profiler,
            panics,
            capacity,
        };
        mac.agent(0, 200);
        mac
    }

    /// js-agent's unit restarted `count` times since the boot, its health URL answering `status`
    /// ([`NOT_PLACEABLE`] when not 200).
    fn agent(&self, count: u32, status: u16) {
        let rig = &self.node.rig;
        rig.manager.set_state(
            AGENT_UNIT,
            UnitState {
                active: ActiveState::Active,
                sub: "running".to_owned(),
                main_pid: Some(4242),
                restarts: Some(UnitRestarts {
                    count,
                    result: if count == 0 { "success" } else { "exit-code" }.to_owned(),
                    exit_status: (count > 0).then_some(1),
                }),
            },
        );
        if status == 200 {
            rig.health.answer(AGENT_URL, 200);
        } else {
            rig.health
                .answer_body(AGENT_URL, status, format!("{NOT_PLACEABLE}\n").as_bytes());
        }
    }

    /// The daemon's two sources read at `unix`: the diagnostic reports, then the capacity.
    fn read_sources(&mut self, unix: u64) {
        let keeper = self
            .node
            .health
            .clone()
            .expect("the daemon reports its health");
        let clock = LinkClock::new(unix, 0);
        poll(&mut self.panics, &keeper, &clock);
        poll(&mut self.capacity, &keeper, &clock);
    }

    /// One heartbeat at `unix` on the coordinator's clock, a minute after the one before on the
    /// daemon's.
    fn beat(&mut self, unix: u64) -> Option<support_mac::Ordered> {
        at(&self.world, unix);
        self.node.rig.clock.advance(60);
        self.node.beat()
    }

    /// A new boot `boot` begun at `boot_unix`: the keeper and the sources start again on the same
    /// directories and programs, and so does the daemon, resuming no turn.
    fn boot(&mut self, boot: &str, boot_unix: u64) {
        let health = keeper(self.health_dir.path(), boot, boot_unix);
        self.panics = PanicSource::new(
            health.clone(),
            Box::new(HostReportDir::at(self.reports.path())),
        );
        self.capacity = CapacitySource::new(
            health.clone(),
            Box::new(self.sysctl.clone()),
            Box::new(self.profiler.clone()),
        );
        self.node.rig.clock.set_boot_id(boot);
        self.node.health = Some(health);
        assert_eq!(self.node.start(), None, "the start resumes no turn");
    }
}

/// Proves: the Mac's incident, from healthy beats to its put back, through the real daemon and
/// coordinator: after a restart with no clean shutdown and the SError report in the diagnostic
/// reports, the Mac's log holds the panic (critical, `board`), the restart after it and the memory
/// 16 GiB short of the baseline; the coordinator raises `hardware_fault` (critical) of the panic,
/// `capacity_regressed`, `unexpected_reboot`, and js-agent's `service_unhealthy` and
/// `service_crash_loop`, the two service alerts naming the panic, the memory and the restart as
/// their likely cause; one repair run by the coordinator drains `alpha` and js-agent and holds
/// the Mac; the acknowledgement and the put back are refused `notes_required` without notes and
/// taken with them; the put back resumes both services in reverse and ends the turn; with the
/// memory whole again and the panic past its week, every alert ends, each journaled cleared, and
/// the log holds the coordinator's repair notes, the acknowledgement and the put back.
///
/// Catches: a Mac's panic or restart not reaching the coordinator through the heartbeat, a Mac's
/// short memory not judged from `hw.memsize`, a Mac not cordoned or not put back, and an alert
/// of the Mac that outlives the repair.
#[test]
fn the_macs_incident_is_raised_cordoned_acknowledged_and_put_back_with_notes() {
    let mut mac = MacHost::new("incident-mac");
    mac.read_sources(HEALTHY_UNIX);
    for second in [0, 15, 30, 150] {
        assert_eq!(mac.beat(HEALTHY_UNIX + second), None);
    }
    mac.world.run_alerts_job();
    assert_eq!(seen_of(&mac.world, HOST), Vec::<Seen>::new());

    // The panic, then a crash: the daemon ends with no orderly stop.
    mac.node.stop();
    mac.node.health = None;
    fs::write(
        mac.reports.path().join("serror.panic"),
        include_bytes!("fixtures/mac_health/serror.panic"),
    )
    .expect("the report");
    mac.sysctl.always(
        &args(&CAPACITY_SYSCTL_ARGS),
        Ok(LaunchctlOutput::success(SHORT)),
    );
    mac.agent(80, 503);
    mac.boot("boot-2", BOOT_2_UNIX);
    assert_eq!(mac.beat(BOOT_2_UNIX + 60), None);
    mac.agent(89, 503);
    mac.read_sources(BOOT_2_UNIX + 100);
    mac.read_sources(BOOT_2_UNIX + 120);
    assert_eq!(mac.beat(BOOT_2_UNIX + 120), None);
    assert_eq!(mac.beat(BOOT_2_UNIX + 300), None);
    mac.agent(95, 503);
    assert_eq!(mac.beat(BOOT_2_UNIX + 720), None);
    let world = mac.world.clone();
    world.run_alerts_job();

    assert_eq!(
        hardware_lines(&world, HOST),
        [
            "baseline capacity_short asserted memory",
            "panic panic_hardware event board",
            "shutdown unexpected_reboot event host",
        ]
    );
    assert_eq!(
        seen_of(&world, HOST),
        [
            seen(Kind::HardwareFault, Critical, "", PANIC),
            seen(Kind::CapacityRegressed, Warning, "", MEMORY),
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
    let looping = the_alert(&world, HOST, Kind::ServiceCrashLoop, AGENT);
    for kind in [
        "hardware_fault: ",
        "capacity_regressed: ",
        "unexpected_reboot: ",
    ] {
        assert!(looping.likely_cause.contains(kind), "{kind} in {looping:?}");
    }
    assert_eq!(
        the_alert(&world, HOST, Kind::CapacityRegressed, "").message,
        "mac-a: Memory 16 GiB short: MemTotal 16777216 kB, was 33554432 kB (inventory: 1 x 32 GiB)"
    );

    let run = the_repair_run(&world);
    assert_eq!(run.by_name, "coordinator");
    let order = first_offer(&run.id, &[pb::MaintenanceKind::Repair]);
    assert_eq!(mac.beat(BOOT_2_UNIX + 780), Some(order.clone()));
    assert_eq!(mac.beat(BOOT_2_UNIX + 840), None);
    assert_eq!(
        mac.node.machine.effects(),
        [format!("drain {SERVICE}"), format!("drain {AGENT}")]
    );
    assert!(mac.node.machine.cordoned(), "the Mac is drained");
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Halted)]);

    at(&world, BOOT_2_UNIX + 900);
    assert_eq!(
        acknowledge(&world, HOST, PANIC, ""),
        Err("notes_required".to_owned())
    );
    assert_eq!(
        acknowledge(&world, HOST, PANIC, "SError; logic board sent for repair"),
        Ok(())
    );
    assert!(the_alert(&world, HOST, Kind::HardwareFault, "").acknowledged);

    // The repaired Mac shuts down in order and boots whole.
    let health = mac
        .node
        .health
        .clone()
        .expect("the daemon reports its health");
    assert!(
        matches!(health.stopping(), GoingDown::Yes(_)),
        "an orderly stop"
    );
    mac.node.stop();
    mac.node.health = None;
    drop(health);
    mac.sysctl.always(
        &args(&CAPACITY_SYSCTL_ARGS),
        Ok(LaunchctlOutput::success(WHOLE)),
    );
    mac.agent(0, 200);
    mac.boot("boot-3", BOOT_3_UNIX);
    mac.read_sources(BOOT_3_UNIX + 30);
    assert_eq!(mac.beat(BOOT_3_UNIX + 60), None);
    assert_eq!(mac.beat(BOOT_3_UNIX + 120), None);
    at(&world, BOOT_3_UNIX + 180);
    assert_eq!(
        put_back(&world, &run.id, HOST, "  "),
        Err("notes_required".to_owned())
    );
    assert_eq!(
        put_back(
            &world,
            &run.id,
            HOST,
            "logic board replaced; memory reads 32 GiB"
        ),
        Ok(())
    );
    let resumed = mac
        .beat(BOOT_3_UNIX + 240)
        .expect("the put back is ordered");
    assert_eq!(
        (resumed.id.as_str(), resumed.action),
        (order.id.as_str(), pb::MaintainAction::PutBack)
    );
    assert_eq!(mac.beat(BOOT_3_UNIX + 300), None);
    assert_eq!(
        mac.node.machine.effects()[2..],
        [format!("resume {AGENT}"), format!("resume {SERVICE}")]
    );
    assert!(!mac.node.machine.cordoned(), "the Mac is back in service");
    assert_eq!(world.steps(&run.id), [(HOST.to_owned(), Step::Done)]);

    let week = 7 * 24 * 3600;
    assert_eq!(mac.beat(BOOT_3_UNIX + 420), None);
    assert_eq!(mac.beat(BOOT_3_UNIX + week), None);
    world.run_alerts_job();
    assert_eq!(seen_of(&world, HOST), Vec::<Seen>::new());
    assert_eq!(standing(&world, HOST), Vec::<String>::new());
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
