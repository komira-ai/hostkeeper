#![cfg(feature = "privileged")]
//! The Linux adapters' unit control as the daemon builds it ([`Adapters::for_platform`]:
//! `systemctl` as a child process of the daemon), as root against the host's systemd and a unit
//! of the hook fixture linked from the test's scratch directory: `start_unit` starts it and
//! `is_active` reports it active, `daemon_reload` makes systemd read its changed unit file, then
//! `stop_unit` stops it and `is_active` reports it not active; a start of a unit systemd does not
//! know is an error naming the command, with systemd's exit 5 for a unit it has not loaded; a stop
//! of that unit is no error. And the memory drop-ins the deb and the rpm ship
//! (`packaging/linux/drop-ins/`), each placed for a unit of the test's own, as systemd loads
//! them: the `MemoryMin=` and `OOMScoreAdjust=` each sets are what systemd reports for the unit,
//! what the kernel holds in its cgroup's `memory.min` and its process's `oom_score_adj`.

mod support;

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_daemon::adapters::{Adapters, host_clock};
use hostkeeper_daemon::cli::DEFAULT_LAUNCHD_UNLOAD_SECS;
use hostkeeper_launchd::{Platform, UnloadWait};
use hostkeeper_privileged::rig::{self, service_unit};
use hostkeeper_steps::systemd::{SYSTEMCTL, SYSTEMD_RUN};
use support::Bench;

/// Catches a Linux unit control that does not reach the host's systemd (the unwired one refused
/// every call), reads another unit, or takes a failed command for done.
#[test]
fn the_linux_unit_control_reloads_starts_and_stops_a_real_unit() {
    let bench = Bench::new("unit_control");
    let rig = &bench.rig;
    let adapters = Adapters::for_platform(
        &Platform::linux(),
        UnloadWait {
            clock: Arc::new(host_clock()),
            bound_secs: DEFAULT_LAUNCHD_UNLOAD_SECS,
        },
    )
    .expect("the Linux set");
    let units = &adapters.units;

    let unit = rig.unit();
    let service = service_unit(&unit);
    let file = rig.unit_file(&unit).expect("write the unit file");
    let path = file.to_str().expect("a UTF-8 path");
    support::run_ok(SYSTEMCTL, &["link", "--system", path]);

    assert_eq!(units.is_active(&service), Ok(false), "linked, not started");
    units.start_unit(&service).expect("start");
    assert_eq!(units.is_active(&service), Ok(true));
    assert_eq!(support::property(&unit, "ActiveState"), "active");
    // A unit that is already active starts without error.
    units.start_unit(&service).expect("start again");

    // The unit file of the running unit changes on disk; systemd reads it again only at the
    // reload. (A unit that is not running may be unloaded at any time, and is read afresh when
    // asked about, so the change is made while it runs.)
    let text = rig.unit_file_text().expect("the unit file text");
    let changed = text.replace("Description=", "Description=reloaded ");
    assert_ne!(changed, text, "the unit file has a Description= line");
    std::fs::write(&file, changed).expect("rewrite the unit file");
    assert_eq!(support::property(&unit, "NeedDaemonReload"), "yes");
    units.daemon_reload().expect("daemon-reload");
    assert_eq!(support::property(&unit, "NeedDaemonReload"), "no");
    assert!(
        support::property(&unit, "Description").starts_with("reloaded "),
        "systemd read the changed unit file"
    );
    assert_eq!(
        units.is_active(&service),
        Ok(true),
        "a reload does not stop it"
    );

    units.stop_unit(&service).expect("stop");
    assert_eq!(units.is_active(&service), Ok(false));
    assert_eq!(support::property(&unit, "ActiveState"), "inactive");
    // A unit that is not running stops without error.
    units.stop_unit(&service).expect("stop again");

    let nowhere = service_unit(&rig.unit());
    let refused = units.start_unit(&nowhere).expect_err("no such unit");
    assert_eq!(refused.action, format!("systemctl start -- {nowhere}"));
    assert_eq!(refused.why, "exit status 5", "{refused}");
    assert_eq!(units.is_active(&nowhere), Ok(false));
    // Nothing of a unit systemd has not loaded runs: the rollback of a first install whose
    // package was never installed stops it without error.
    assert_eq!(units.stop_unit(&nowhere), Ok(()));
}

/// The drop-in the packages install for each unit, as `packaging/linux/drop-ins/` holds it.
const DROP_IN: &str = "hostkeeper-memory.conf";

/// Where systemd reads unit files and drop-ins made at run time; the test's drop-ins go here,
/// for units of the test's own names, and nowhere a unit of the host reads.
const RUNTIME_UNITS: &str = "/run/systemd/system";

/// The shipped drop-in for `unit`.
fn shipped(unit: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/linux/drop-ins")
        .join(format!("{unit}.d"))
        .join(DROP_IN);
    fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
}

/// The value of `key` in a drop-in's text, if it sets it.
fn value<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    text.lines()
        .find_map(|line| line.strip_prefix(key)?.strip_prefix('='))
}

/// A `MemoryMin=` amount in bytes, its K, M, G or T suffix a power of 1024
/// (systemd.resource-control(5)).
fn bytes(amount: &str) -> u64 {
    let (digits, shift) = [('K', 10), ('M', 20), ('G', 30), ('T', 40)]
        .iter()
        .find_map(|(suffix, shift)| amount.strip_suffix(*suffix).map(|d| (d, *shift)))
        .unwrap_or((amount, 0));
    let n: u64 = digits
        .parse()
        .unwrap_or_else(|e| panic!("MemoryMin={amount}: {e}"));
    n << shift
}

/// `properties` of the unit named `name` in full (`.service`, `.slice`).
fn show(name: &str, properties: &[&str]) -> std::collections::BTreeMap<String, String> {
    let wanted = format!("--property={}", properties.join(","));
    rig::parse_show(&support::run_ok(
        SYSTEMCTL,
        &["show", "--system", wanted.as_str(), "--", name],
    ))
}

/// A file of the kernel's, trimmed.
fn kernel(path: &str) -> String {
    fs::read_to_string(path)
        .unwrap_or_else(|e| panic!("read {path}: {e}"))
        .trim()
        .to_owned()
}

/// A drop-in directory the test made under [`RUNTIME_UNITS`]: removed, and systemd reloaded,
/// when dropped, after stopping `stop` if one is named.
struct PlacedDropIn {
    dir: PathBuf,
    stop: Option<String>,
}

impl PlacedDropIn {
    /// Writes `text` as the drop-in of the unit named `name` in full.
    fn new(name: &str, text: &str, stop: Option<String>) -> PlacedDropIn {
        let dir = Path::new(RUNTIME_UNITS).join(format!("{name}.d"));
        fs::create_dir_all(&dir).expect("make the drop-in directory");
        fs::write(dir.join(DROP_IN), text).expect("write the drop-in");
        PlacedDropIn { dir, stop }
    }
}

impl Drop for PlacedDropIn {
    fn drop(&mut self) {
        if let Some(name) = &self.stop {
            let _ = support::run(SYSTEMCTL, &["stop", "--system", name.as_str()]);
        }
        let _ = fs::remove_dir_all(&self.dir);
        let _ = support::run(SYSTEMCTL, &["daemon-reload"]);
    }
}

/// Catches a shipped memory drop-in that systemd would not read as the packaging tests do: a
/// key systemd ignores or refuses, an amount whose suffix it reads in other units, a section it
/// does not apply to the unit, or a setting that does not reach the kernel. Each service
/// drop-in (systemd-networkd's, ssh's and sshd's) is placed for a linked unit of the hook
/// fixture, the slice's for a slice of the test's own with a transient unit in it; systemd's
/// `MemoryMin=` and `OOMScoreAdjust=` for the unit, the cgroup's `memory.min` and the main
/// process's `oom_score_adj` are each what the file says, or systemd's own score where the
/// drop-in sets none.
#[test]
fn the_shipped_memory_drop_ins_reach_systemd_and_the_kernel() {
    let bench = Bench::new("memory_drop_ins");
    let rig = &bench.rig;
    let default_score = kernel("/proc/1/oom_score_adj");
    let mut placed = Vec::new();
    for shipped_for in ["ssh.service", "sshd.service", "systemd-networkd.service"] {
        let text = shipped(shipped_for);
        let unit = rig.unit();
        let name = service_unit(&unit);
        let file = rig.unit_file(&unit).expect("write the unit file");
        let path = file.to_str().expect("a UTF-8 path");
        support::run_ok(SYSTEMCTL, &["link", "--system", path]);
        placed.push(PlacedDropIn::new(&name, &text, None));
        support::run_ok(SYSTEMCTL, &["daemon-reload"]);
        support::run_ok(SYSTEMCTL, &["start", "--system", name.as_str()]);

        let min = bytes(value(&text, "MemoryMin").expect("the drop-in sets MemoryMin="));
        let score = value(&text, "OOMScoreAdjust").unwrap_or(default_score.as_str());
        let props = show(
            &name,
            &[
                "MemoryMin",
                "OOMScoreAdjust",
                "ControlGroup",
                "MainPID",
                "DropInPaths",
            ],
        );
        assert!(
            props["DropInPaths"].contains(DROP_IN),
            "{shipped_for}: systemd read no drop-in: {props:?}"
        );
        assert_eq!(props["MemoryMin"], min.to_string(), "{shipped_for}");
        assert_eq!(props["OOMScoreAdjust"], score, "{shipped_for}");
        let cgroup = format!("/sys/fs/cgroup{}/memory.min", props["ControlGroup"]);
        assert_eq!(kernel(&cgroup), min.to_string(), "{shipped_for}");
        let pid = &props["MainPID"];
        assert_ne!(pid, "0", "{shipped_for}: the unit runs");
        assert_eq!(
            kernel(&format!("/proc/{pid}/oom_score_adj")),
            score,
            "{shipped_for}"
        );
    }

    // The slice: one of the test's own, at the root (no `-` in its name, so no parent of its
    // own), with a transient unit of the fixture in it so that systemd makes its cgroup.
    let slice = format!("hkcimemory{}.slice", std::process::id());
    let text = shipped("system.slice");
    placed.push(PlacedDropIn::new(&slice, &text, Some(slice.clone())));
    support::run_ok(SYSTEMCTL, &["daemon-reload"]);
    let unit = rig.unit();
    let mut serve = rig.serve_command(&unit);
    serve.insert(1, format!("--slice={slice}").into());
    support::run_ok(SYSTEMD_RUN, &serve);
    let min = bytes(value(&text, "MemoryMin").expect("the drop-in sets MemoryMin="));
    let props = show(&slice, &["MemoryMin", "ControlGroup", "DropInPaths"]);
    assert!(
        props["DropInPaths"].contains(DROP_IN),
        "the slice: systemd read no drop-in: {props:?}"
    );
    assert_eq!(props["MemoryMin"], min.to_string());
    let cgroup = format!("/sys/fs/cgroup{}/memory.min", props["ControlGroup"]);
    assert_eq!(kernel(&cgroup), min.to_string());
    drop(placed);
}
