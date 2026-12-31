//! The incident's Linux host, scripted (docs/design/host-health-alerts.md, sections 1 and 8): a
//! build host `host-a` of sixteen 16 GiB modules, `DIMM A1` to `DIMM D4`, whose daemon reports its
//! hardware health through the real health keeper (`HealthKeeper`, its state file in a scratch
//! directory) and the real BMC reader (`SelReader`), and whose js-agent (`js-agent-crun.service`)
//! the daemon observes as it observes every service.
//!
//! What the host's files and devices say is the test's: a scratch root stands for its `/proc` and
//! `/sys` (`MemTotal` in `proc/meminfo`, the SMBIOS memory devices under `sys/firmware/dmi`, the
//! boot's start in `proc/stat`), a fake BMC ([`FakeBmc`]) answers the IPMI requests of the
//! reader's table from the SEL and SDR fixtures of `tests/fixtures/sel/incident.sel` and
//! `tests/fixtures/sdr/names.sdr`, and the rig's fake service manager and health client answer
//! for js-agent's unit and health URL. A daemon's hardware sources run on workers of their own on
//! a host; here the test reads the SEL when the incident has it read ([`Incident::read_sel`]),
//! each at a time it gives.
//!
//! The host crashes as the incident's did ([`Incident::crash`]): the daemon ends with no clean
//! shutdown, the host boots again 16 GiB short with `DIMM D1` empty, its BMC holding the
//! uncorrectable error of `DIMM D1` before the reboot, and js-agent restarts in a loop, its health
//! URL answering `503 not placeable`. The person who replaces the module powers the host off
//! cleanly and it boots whole again ([`Incident::repaired`]).

use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex};

use hostkeeper_daemon::capacity::{MEMINFO, SMBIOS_ENTRIES};
use hostkeeper_daemon::hardware_sources::poll;
use hostkeeper_daemon::host_health::{BootFacts, HealthKeeper, PROC_STAT};
use hostkeeper_daemon::ipmi::{BmcPort, BmcRequest};
use hostkeeper_daemon::sel_source::SelReader;
use hostkeeper_daemon::shutdown_probe::{GoingDown, ShutdownProbe};
use hostkeeper_link::testing::{FakeClock as LinkClock, RecordingLog};
use hostkeeper_observe::{ActiveState, ObserveError, UnitRestarts, UnitState};

use crate::support::{Scratch, manifest_with};
use crate::support_e2e::{World, one_at_a_time};
use crate::support_incident::{at, install_memory};
use crate::support_linux::{Due, Machine, Node, Ordered};
use crate::support_maintain::DRAINS;

/// The host, and its group.
pub const HOST: &str = "host-a";
pub const GROUP: &str = "builders";
/// The job agent, its unit and its health URL (a key of the rig's fake health client, which
/// nothing dials).
pub const AGENT: &str = "js-agent";
pub const AGENT_UNIT: &str = "js-agent-crun.service";
pub const AGENT_URL: &str = "http://127.0.0.1:9302/healthz";
/// What js-agent's health URL answers once the job service refuses the host's new shape, as the
/// first line of its body.
pub const NOT_PLACEABLE: &str = "503 not placeable: memory differs from the host's registration";

/// `MemTotal` before the fault and after it, KiB (section 1: 255.9 GiB and 239.9 GiB).
pub const BEFORE_KIB: u64 = 268_320_876;
pub const AFTER_KIB: u64 = 251_543_660;
/// What the inventory holds of the host: 256 GiB in sixteen modules.
pub const INSTALLED_BYTES: u64 = 256 << 30;
pub const MODULES: u32 = 16;
/// The module the fault takes out.
pub const DIMM: &str = "DIMM D1";

/// The boots of the host: the healthy one, the one after the fault (03:01:40Z, the SEL's boot
/// entry 20 seconds before), and the one after the repair, with when each began.
pub const BOOT_1: &str = "boot-1";
pub const BOOT_1_UNIX: u64 = 1_795_000_000;
pub const BOOT_2: &str = "boot-2";
pub const BOOT_2_UNIX: u64 = 1_795_662_100;
pub const BOOT_3: &str = "boot-3";
pub const BOOT_3_UNIX: u64 = 1_795_690_000;

/// The seconds the replay reads at: a healthy afternoon before; 03:04Z, the first heartbeat after
/// the reboot; 03:05Z; 03:09Z, when the daemon has read the BMC; 03:14Z, ten minutes after
/// js-agent's first unhealthy heartbeat.
pub const HEALTHY_UNIX: u64 = 1_795_640_000;
pub const AT_0304: u64 = 1_795_662_240;
pub const AT_0305: u64 = 1_795_662_300;
pub const AT_0309: u64 = 1_795_662_540;
pub const AT_0314: u64 = 1_795_662_840;

/// The SEL's last erase, and its last addition once it holds the incident's entries (the boot
/// entry's time).
const ERASED: u32 = 1_790_000_000;
const ADDED: u32 = 1_795_662_080;
/// The SDR's last addition.
const SDR_ADDED: u32 = 1_794_000_000;

const INCIDENT_SEL: &str = include_str!("../fixtures/sel/incident.sel");
const NAMES_SDR: &str = include_str!("../fixtures/sdr/names.sdr");

/// The completion code of a record that is not there, and the SEL's first and last record ids.
const NOT_PRESENT: u8 = 0xCB;
const FIRST_RECORD: u16 = 0x0000;
const LAST_RECORD: u16 = 0xFFFF;

/// The records of a fixture: one per line of hex bytes, `#` lines are comments.
fn fixture(text: &str) -> Vec<Vec<u8>> {
    text.lines()
        .filter(|line| !line.starts_with('#') && !line.trim().is_empty())
        .map(|line| {
            line.split_whitespace()
                .map(|byte| u8::from_str_radix(byte, 16).expect("a hex byte"))
                .collect()
        })
        .collect()
}

fn record_id(record: &[u8]) -> u16 {
    u16::from_le_bytes([record[0], record[1]])
}

/// The answer to a `Get SEL Entry` or `Get SDR` of `id` in `records`: the next id and the record,
/// or "not present".
fn walk(records: &[Vec<u8>], id: u16) -> Vec<u8> {
    let at = if id == FIRST_RECORD {
        (!records.is_empty()).then_some(0)
    } else {
        records.iter().position(|r| record_id(r) == id)
    };
    at.map_or_else(
        || vec![NOT_PRESENT],
        |i| {
            let next = records.get(i + 1).map_or(LAST_RECORD, |r| record_id(r));
            let mut answer = vec![0];
            answer.extend(next.to_le_bytes());
            answer.extend(&records[i]);
            answer
        },
    )
}

/// What the fake BMC holds.
struct Held {
    sel: Vec<Vec<u8>>,
    added: u32,
    sdr: Vec<Vec<u8>>,
}

/// The host's BMC: its SEL, empty until the fault ([`FakeBmc::fault`]), and its SDR, which names
/// sensor `#0x53` `DIMM_D1`. It answers the requests of the reader's table as a BMC does.
pub struct FakeBmc(Mutex<Held>);

impl FakeBmc {
    /// A BMC whose SEL is empty, last erased at [`ERASED`].
    fn empty() -> Arc<FakeBmc> {
        Arc::new(FakeBmc(Mutex::new(Held {
            sel: Vec::new(),
            added: ERASED,
            sdr: fixture(NAMES_SDR),
        })))
    }

    /// The SEL holds the incident's entries: two corrected errors of `DIMM D1` in the hour, its
    /// uncorrectable error at 03:00:12Z and the boot at 03:01:20Z.
    fn fault(&self) {
        let mut held = self.0.lock().expect("the BMC");
        held.sel = fixture(INCIDENT_SEL);
        held.added = ADDED;
    }
}

impl BmcPort for FakeBmc {
    fn ask(&self, request: BmcRequest) -> io::Result<Vec<u8>> {
        let held = self.0.lock().expect("the BMC");
        Ok(match request {
            BmcRequest::DeviceId => vec![
                0, 0x20, 0x81, 0x03, 0x45, 0x02, 0xbf, 0x57, 0x01, 0, 0x23, 0,
            ],
            BmcRequest::SelInfo => {
                let count = u16::try_from(held.sel.len()).expect("a count");
                let mut answer = vec![0, 0x51];
                answer.extend(count.to_le_bytes());
                answer.extend([0xff, 0xff]);
                answer.extend(held.added.to_le_bytes());
                answer.extend(ERASED.to_le_bytes());
                answer.push(0x02);
                answer
            }
            BmcRequest::SelEntry(id) => walk(&held.sel, id),
            BmcRequest::SdrInfo => {
                let count = u16::try_from(held.sdr.len()).expect("a count");
                let mut answer = vec![0, 0x51];
                answer.extend(count.to_le_bytes());
                answer.extend([0xff, 0xff]);
                answer.extend(SDR_ADDED.to_le_bytes());
                answer.extend([0, 0, 0, 0, 0]);
                answer
            }
            BmcRequest::Sdr(id) => walk(&held.sdr, id),
        })
    }
}

/// The host's shutdown, as systemd tells the daemon at its stop: a power-off. It is asked only at
/// an orderly stop ([`HealthKeeper::stopping`]); a crash asks nothing, and leaves the marker
/// `running`.
struct PowerOff;

impl ShutdownProbe for PowerOff {
    fn going_down(&self) -> GoingDown {
        GoingDown::Yes("the system powers off".to_owned())
    }
}

fn file(root: &Path, path: &str, bytes: &[u8]) {
    let at = root.join(path);
    fs::create_dir_all(at.parent().expect("a parent")).expect("the directory");
    fs::write(at, bytes).expect("written");
}

/// One SMBIOS 2.8 memory device (type 17, 0x28 bytes) of the size word `size` (MiB), the device
/// locator `locator` and the bank locator `bank`, its strings as a firmware writes them.
fn type17(handle: u16, size: u16, locator: &str, bank: &str) -> Vec<u8> {
    let mut raw = vec![0u8; 0x28];
    raw[0] = 17;
    raw[1] = 0x28;
    raw[2..4].copy_from_slice(&handle.to_le_bytes());
    raw[0x04..0x06].copy_from_slice(&0x1000u16.to_le_bytes());
    raw[0x06..0x08].copy_from_slice(&0xFFFEu16.to_le_bytes());
    raw[0x08..0x0A].copy_from_slice(&72u16.to_le_bytes());
    raw[0x0A..0x0C].copy_from_slice(&64u16.to_le_bytes());
    raw[0x0C..0x0E].copy_from_slice(&size.to_le_bytes());
    raw[0x0E] = 0x09;
    raw[0x10] = 1;
    raw[0x11] = 2;
    raw[0x12] = 0x1A;
    raw[0x17] = 3;
    raw[0x18] = 4;
    for s in [locator, bank, "Vendor", "00000000"] {
        raw.extend_from_slice(s.as_bytes());
        raw.push(0);
    }
    raw.push(0);
    raw
}

/// The host's memory under `root`: `MemTotal` of `kib`, and its sixteen slots, each of 16 GiB
/// but [`DIMM`] when `d1_empty`, which then reads empty as the firmware lists a module it mapped
/// out.
fn memory(root: &Path, kib: u64, d1_empty: bool) {
    file(
        root,
        MEMINFO,
        format!("MemTotal:       {kib} kB\n").as_bytes(),
    );
    let mut instance = 0;
    for bank in ['A', 'B', 'C', 'D'] {
        for slot in 1..=4 {
            let locator = format!("DIMM {bank}{slot}");
            let size = if d1_empty && locator == DIMM {
                0
            } else {
                0x4000
            };
            let raw = type17(
                0x1100 + instance,
                size,
                &locator,
                &format!("P0_Node0_Channel{bank}"),
            );
            file(root, &format!("{SMBIOS_ENTRIES}/17-{instance}/raw"), &raw);
            instance += 1;
        }
    }
    file(
        root,
        &format!("{SMBIOS_ENTRIES}/16-0/raw"),
        &[16, 4, 0, 0, 0, 0],
    );
}

/// A unit `active`, restarted `count` times, its last result `result`.
fn unit(active: ActiveState, count: u32, result: &str, exit_status: Option<i32>) -> UnitState {
    UnitState {
        active,
        sub: format!("{active:?}").to_lowercase(),
        main_pid: (active == ActiveState::Active).then_some(4242),
        restarts: Some(UnitRestarts {
            count,
            result: result.to_owned(),
            exit_status,
        }),
    }
}

/// How the replay is set up.
#[derive(Clone, Copy, Debug, Default)]
pub struct Setup {
    /// The inventory holds no installed memory of the host: its capacity is not judged.
    pub no_inventory: bool,
}

/// The incident's host on the coordinator of `world`: its node, its health keeper's state
/// directory, its root and its BMC, and the BMC reader of the daemon running now.
pub struct Incident {
    pub world: Arc<World>,
    pub node: Node,
    health_dir: Scratch,
    root: Scratch,
    bmc: Arc<FakeBmc>,
    sel: SelReader,
}

impl Incident {
    /// `host-a` of the group `builders` on a coordinator that keeps its hosts' health in files
    /// beside its state, at [`HEALTHY_UNIX`]: the inventory holds its 256 GiB (unless `setup`
    /// says not), and its daemon has started in [`BOOT_1`], whole, js-agent healthy.
    pub fn new(test: &str, setup: Setup) -> Incident {
        let world = World::with_health_files(test, HEALTHY_UNIX);
        world.group(GROUP, &[HOST], one_at_a_time());
        if !setup.no_inventory {
            install_memory(&world, HOST, INSTALLED_BYTES, MODULES);
        }
        let health_dir = Scratch::new(&format!("{test}-health"));
        let root = Scratch::new(&format!("{test}-root"));
        memory(root.path(), BEFORE_KIB, false);
        let bmc = FakeBmc::empty();
        let keeper = open(&health_dir, &root, BOOT_1, BOOT_1_UNIX);
        let sel = SelReader::new(bmc.clone(), root.path().join(PROC_STAT));
        let node = Node::reporting(
            &world,
            test,
            HOST,
            GROUP,
            Machine::new(&format!("{test}-{HOST}"), Due::Nothing),
            Some(keeper),
        );
        let text = manifest_with(AGENT, "1.0.0", DRAINS)
            + &format!("\n[units]\nrun = [\"{AGENT_UNIT}\"]\n\n[health]\nurl = \"{AGENT_URL}\"\n");
        node.rig.add_with(AGENT, "1.0.0", &text);
        node.rig.store.link(AGENT, "current", "1.0.0");
        let incident = Incident {
            world,
            node,
            health_dir,
            root,
            bmc,
            sel,
        };
        incident.agent_healthy();
        incident
    }

    /// js-agent runs, never restarted, and its health URL answers 200.
    pub fn agent_healthy(&self) {
        let rig = &self.node.rig;
        rig.manager
            .set_state(AGENT_UNIT, unit(ActiveState::Active, 0, "success", None));
        rig.health.answer(AGENT_URL, 200);
    }

    /// js-agent's unit has restarted `count` times since the boot, its last run exiting 1, and
    /// its health URL answers [`NOT_PLACEABLE`] while it runs.
    pub fn agent_looping(&self, count: u32) {
        let rig = &self.node.rig;
        rig.manager.set_state(
            AGENT_UNIT,
            unit(ActiveState::Active, count, "exit-code", Some(1)),
        );
        rig.health
            .answer_body(AGENT_URL, 503, format!("{NOT_PLACEABLE}\n").as_bytes());
    }

    /// The host's memory reads 16 GiB short, [`DIMM`] empty (`short`), or whole.
    pub fn memory_short(&self, short: bool) {
        let kib = if short { AFTER_KIB } else { BEFORE_KIB };
        memory(self.root.path(), kib, short);
    }

    /// js-agent's health URL refuses the next `probes` connections, as a listener that is not
    /// there.
    pub fn agent_refusing(&self, probes: usize) {
        for _ in 0..probes {
            self.node.rig.health.then(
                AGENT_URL,
                Err(ObserveError::Unreachable {
                    url: AGENT_URL.to_owned(),
                    why: "connection refused".to_owned(),
                }),
            );
        }
    }

    /// The daemon reads the BMC's event log at `unix`, as its worker does every minute: how many
    /// records it holds anew.
    pub fn read_sel(&mut self, unix: u64) -> usize {
        let keeper = self
            .node
            .health
            .clone()
            .expect("the daemon reports its health");
        poll(&mut self.sel, &keeper, &LinkClock::new(unix, 0))
    }

    /// One heartbeat of the daemon at `unix` on the coordinator's clock, a minute after the one
    /// before on the daemon's; the order its answer gave, if any.
    pub fn beat(&mut self, unix: u64) -> Option<Ordered> {
        at(&self.world, unix);
        self.node.rig.clock.advance(60);
        self.node.beat()
    }

    /// The host crashes and boots again in [`BOOT_2`]: the daemon ends with no orderly stop, so
    /// the keeper's marker stays `running`; in the new boot `MemTotal` reads [`AFTER_KIB`] and
    /// [`DIMM`] is empty, the BMC holds the incident's entries, js-agent restarts in a loop (80
    /// times so far) and answers [`NOT_PLACEABLE`]; a new daemon starts with a new keeper and a
    /// new BMC reader, and resumes nothing. With `wiped`, the keeper's state directory is empty
    /// at the new start, as a daemon whose state file was lost finds it.
    pub fn crash(&mut self, wiped: bool) {
        self.node.stop();
        self.node.health = None;
        memory(self.root.path(), AFTER_KIB, true);
        self.bmc.fault();
        self.agent_looping(80);
        if wiped {
            for entry in fs::read_dir(self.health_dir.path()).expect("the state directory") {
                let path = entry.expect("an entry").path();
                fs::remove_file(&path).expect("removed");
            }
        }
        self.boot(BOOT_2, BOOT_2_UNIX);
    }

    /// The person who replaces [`DIMM`] powers the host off cleanly (the keeper writes `clean`
    /// at the daemon's orderly stop) and it boots whole in [`BOOT_3`], js-agent healthy; the new
    /// daemon resumes nothing.
    pub fn repaired(&mut self) {
        let keeper = self
            .node
            .health
            .clone()
            .expect("the daemon reports its health");
        assert!(
            matches!(keeper.stopping(), GoingDown::Yes(_)),
            "an orderly stop"
        );
        self.node.stop();
        self.node.health = None;
        drop(keeper);
        memory(self.root.path(), BEFORE_KIB, false);
        self.agent_healthy();
        self.boot(BOOT_3, BOOT_3_UNIX);
    }

    /// A new boot `boot` that began at `boot_unix`: the keeper, the BMC reader and the daemon
    /// start again on the same directories.
    fn boot(&mut self, boot: &str, boot_unix: u64) {
        let keeper = open(&self.health_dir, &self.root, boot, boot_unix);
        self.sel = SelReader::new(self.bmc.clone(), self.root.path().join(PROC_STAT));
        self.node.rig.clock.set_boot_id(boot);
        self.node.health = Some(keeper);
        assert_eq!(self.node.start(), None, "the start resumes no turn");
    }
}

/// The daemon's health keeper over `dir` in the boot `boot` that began at `boot_unix`, reading
/// the capacity of `root`, whose `proc/stat` it first writes.
fn open(dir: &Scratch, root: &Scratch, boot: &str, boot_unix: u64) -> Arc<HealthKeeper> {
    file(
        root.path(),
        PROC_STAT,
        format!("cpu  1 2 3\nbtime {boot_unix}\n").as_bytes(),
    );
    let keeper = HealthKeeper::open(
        dir.path(),
        BootFacts {
            boot_id: Some(boot.to_owned()),
            boot_unix,
            machine_id: "machine-host-a".to_owned(),
        },
        Box::new(PowerOff),
        Arc::new(RecordingLog::default()),
    )
    .reading_capacity(Some(root.path()));
    Arc::new(keeper)
}
