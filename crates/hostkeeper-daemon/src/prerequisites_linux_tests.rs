//! The tests of `prerequisites` on a Linux host: the sink over a scripted Debian or Ubuntu host,
//! whose `dpkg-query` and `apt-get` (behind `env`) count their calls, an injected clock and a
//! dispatcher that runs a pass where it is started; the report, the reasons, the waits and the
//! log lines are asserted by equality.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use hostkeeper_install::repository::InstallerLock;
use hostkeeper_launchd::{Launchctl, LaunchctlError, LaunchctlOutput};
use hostkeeper_link::Job;
use hostkeeper_link::testing::{FakeClock, RecordingLog};
use hostkeeper_testkit::Scratch;

use super::*;
use crate::apt_packages::{AptPorts, DPKG_QUERY};
use crate::xcode_clt::FileCheck;

const START: u64 = 2_000_000_000;
const CRUN: &str = "crun";
const VERSION: &str = "1.14.1-1";
const XCODE: &str = "xcode-command-line-tools";
const INSTALL_FAILURE: &str =
    "apt-get install failed with exit code 100: E: Unable to locate package crun";
const BUSY: &str =
    "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (apt-get)";

fn scratch(name: &str) -> Scratch {
    let exe = std::env::current_exe().expect("the test binary");
    let target = exe.ancestors().nth(3).expect("the target directory");
    Scratch::under(&target.join("tmp"), name).expect("a scratch directory")
}

/// A dispatcher that runs each job where it is started.
struct Inline;

impl Dispatch for Inline {
    fn start(&self, job: Job) {
        job();
    }
}

/// What the scripted host does.
struct Host {
    /// Whether `dpkg-query` is on its disk.
    apt: bool,
    /// The version of each installed package.
    installed: BTreeMap<String, String>,
    /// The version `apt-get install` installs.
    candidate: String,
    install_code: i32,
    install_stderr: String,
    /// Whether the install leaves the package installed when it exits 0.
    install_installs: bool,
    /// `<program> <package>` of each call, in order.
    calls: Vec<String>,
    /// Whether the installer lock was held (by the sink) at each install.
    locked_at_install: Vec<bool>,
}

/// The host's programs, which count their calls in one list.
struct Machine {
    host: Mutex<Host>,
    lock: PathBuf,
}

impl Machine {
    fn host(&self) -> MutexGuard<'_, Host> {
        self.host.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn run(&self, program: &str, args: &[String]) -> Result<LaunchctlOutput, LaunchctlError> {
        let package = args.last().cloned().unwrap_or_default();
        let held = program == "apt-get"
            && InstallerLock::new(&self.lock)
                .try_hold()
                .expect("the lock file opens")
                .is_none();
        let mut host = self.host();
        host.calls.push(format!("{program} {package}"));
        if program == "dpkg-query" {
            return Ok(match host.installed.get(&package) {
                Some(version) => {
                    LaunchctlOutput::success(&format!("install ok installed {version}\n"))
                }
                None => LaunchctlOutput::exit(
                    1,
                    &format!("dpkg-query: no packages found matching {package}\n"),
                ),
            });
        }
        host.locked_at_install.push(held);
        if host.install_code == 0 && host.install_installs {
            let candidate = host.candidate.clone();
            host.installed.insert(package, candidate);
        }
        Ok(LaunchctlOutput::exit(
            host.install_code,
            &host.install_stderr,
        ))
    }
}

/// One program of the host.
struct Port(Arc<Machine>, &'static str);

impl Launchctl for Port {
    fn run(&self, args: &[String]) -> Result<LaunchctlOutput, LaunchctlError> {
        self.0.run(self.1, args)
    }
}

/// The host's disk: `dpkg-query` is a file there when the host has apt.
struct Disk(Arc<Machine>);

impl FileCheck for Disk {
    fn is_file(&self, path: &Path) -> bool {
        path == Path::new(DPKG_QUERY) && self.0.host().apt
    }
}

/// The sink, the host under it and the fakes it was given.
struct Rig {
    sink: Prerequisites,
    machine: Arc<Machine>,
    clock: Arc<FakeClock>,
    log: Arc<RecordingLog>,
    _scratch: Scratch,
}

/// A Debian host with apt and no package of the set installed.
fn debian(name: &str) -> Rig {
    let scratch = scratch(name);
    let lock = scratch.path().join("installer.lock");
    let machine = Arc::new(Machine {
        host: Mutex::new(Host {
            apt: true,
            installed: BTreeMap::new(),
            candidate: VERSION.to_owned(),
            install_code: 0,
            install_stderr: String::new(),
            install_installs: true,
            calls: Vec::new(),
            locked_at_install: Vec::new(),
        }),
        lock: lock.clone(),
    });
    let packages = AptPackages::new(AptPorts {
        query: Box::new(Port(Arc::clone(&machine), "dpkg-query")),
        install: Box::new(Port(Arc::clone(&machine), "apt-get")),
        files: Box::new(Disk(Arc::clone(&machine))),
        lock,
        lock_wait_secs: 300,
    });
    let clock = Arc::new(FakeClock::new(START, 7));
    let log = Arc::new(RecordingLog::default());
    Rig {
        sink: Prerequisites::new(
            HostSteps::Linux(packages),
            clock.clone(),
            Arc::new(Inline),
            log.clone(),
        ),
        machine,
        clock,
        log,
        _scratch: scratch,
    }
}

fn set(names: &[&str]) -> PushedPrerequisites {
    let names: Vec<String> = names.iter().map(|name| (*name).to_owned()).collect();
    PushedPrerequisites {
        digest: rules::digest(&names),
        names,
    }
}

fn calls(of: &[&str]) -> Vec<String> {
    of.iter().map(|call| (*call).to_owned()).collect()
}

impl Rig {
    fn calls(&self) -> Vec<String> {
        self.machine.host().calls.clone()
    }

    fn host(&self) -> MutexGuard<'_, Host> {
        self.machine.host()
    }

    /// The state of the first prerequisite, from a report.
    fn state(&self) -> PrerequisiteState {
        self.sink.report().states[0].clone()
    }

    fn at(&self, unix: u64) {
        self.clock.set_unix(unix);
    }
}

/// Proves a host missing `crun` looks, runs exactly one install, under the installer lock, looks
/// again, and reports `crun` present with the version installed, the
/// time of the look and no failure; a later report and the same set again run nothing.
///
/// Catches: a Linux host that holds the set and runs nothing, an install run twice, or a version
/// lost from the report.
#[test]
fn a_host_missing_crun_installs_it_once_and_reports_it_present() {
    let rig = debian("prereq-linux-install");
    let held = set(&[CRUN]);
    rig.sink.apply(&held);
    assert_eq!(
        rig.calls(),
        calls(&["dpkg-query crun", "apt-get crun", "dpkg-query crun"])
    );
    assert_eq!(rig.host().locked_at_install, [true]);
    assert_eq!(
        rig.sink.report().states,
        [PrerequisiteState {
            name: CRUN.to_owned(),
            status: PrerequisiteStatus::Present,
            version: VERSION.to_owned(),
            reason: String::new(),
            failures: 0,
            next_try_unix: 0,
            seen_unix: START,
        }]
    );
    rig.sink.report();
    rig.sink.apply(&held);
    assert_eq!(rig.calls().len(), 3);
    assert_eq!(
        rig.log.lines(),
        [
            format!(
                "host prerequisites {}: 1 prerequisite held",
                &held.digest[..12]
            ),
            format!("host prerequisites: {CRUN} is not on the host, installing it"),
            format!("host prerequisites: {CRUN} is present, version {VERSION}"),
        ]
    );
}

/// Proves a host that has `crun` runs only the look, never `apt-get`, and reports it present with
/// its installed version.
#[test]
fn a_host_that_has_crun_only_looks() {
    let rig = debian("prereq-linux-present");
    rig.host()
        .installed
        .insert(CRUN.to_owned(), "1.9-1".to_owned());
    rig.sink.apply(&set(&[CRUN]));
    assert_eq!(rig.calls(), calls(&["dpkg-query crun"]));
    let state = rig.state();
    assert_eq!(
        (state.status, state.version.as_str()),
        (PrerequisiteStatus::Present, "1.9-1")
    );
}

/// Proves a failed install is `FAILED` with apt's reason, one failure and the next try 30 minutes
/// on; no report or set before then runs a program; at that time one more look and install run,
/// and the wait after each next failure doubles, at most 24 hours.
#[test]
fn a_failed_install_waits_30_minutes_then_twice_as_long_to_the_cap() {
    let rig = debian("prereq-linux-backoff");
    rig.host().install_code = 100;
    rig.host().install_stderr = "E: Unable to locate package crun\n".to_owned();
    let held = set(&[CRUN]);
    rig.sink.apply(&held);
    assert_eq!(rig.calls(), calls(&["dpkg-query crun", "apt-get crun"]));
    assert_eq!(
        rig.state(),
        PrerequisiteState {
            name: CRUN.to_owned(),
            status: PrerequisiteStatus::Failed,
            version: String::new(),
            reason: INSTALL_FAILURE.to_owned(),
            failures: 1,
            next_try_unix: START + FIRST_WAIT_SECS,
            seen_unix: START,
        }
    );
    assert_eq!(
        rig.log.lines()[2],
        format!(
            "error: host prerequisites: {CRUN} failed (1 in a row), next try in 1800 s: {INSTALL_FAILURE}"
        )
    );
    let mut tries = 1;
    for (failures, wait) in [
        (2, 3600),
        (3, 7200),
        (4, 14_400),
        (5, 28_800),
        (6, 57_600),
        (7, MAX_WAIT_SECS),
        (8, MAX_WAIT_SECS),
    ] {
        let previous = rig.state().next_try_unix;
        rig.at(previous - 1);
        rig.sink.report();
        rig.sink.apply(&held);
        assert_eq!(rig.calls().len(), 2 * tries, "no try before its time");
        rig.at(previous);
        let state = rig.state();
        tries += 1;
        assert_eq!(rig.calls().len(), 2 * tries, "one try at its time");
        assert_eq!(state.status, PrerequisiteStatus::Failed);
        assert_eq!(state.failures, failures);
        assert_eq!(state.next_try_unix, previous + wait);
    }
}

/// Proves a Linux host with no `dpkg-query` (an OpenRC host on Alpine Linux) reports each package
/// of the set `FAILED` with a reason that says the host has no apt, runs no program, and tries
/// again after the normal wait.
#[test]
fn a_host_without_dpkg_query_reports_failed_naming_why() {
    let rig = debian("prereq-linux-no-apt");
    rig.host().apt = false;
    rig.sink.apply(&set(&[CRUN]));
    assert!(rig.calls().is_empty());
    let state = rig.state();
    assert_eq!(
        (state.status, state.reason.as_str(), state.failures),
        (
            PrerequisiteStatus::Failed,
            "this host has no /usr/bin/dpkg-query: crun is a package of the distribution's archive, installed with apt, and this host has no apt to install it with",
            1
        )
    );
    assert_eq!(state.next_try_unix, START + FIRST_WAIT_SECS);
}

/// Proves an installer lock held by another install (a service's) is a `FAILED` with its reason
/// and the normal wait: the look runs, `apt-get` does not, and nothing waits for the lock; the
/// next try after the wait, with the lock free, installs.
///
/// Catches: an install beside a service's install, or a pass that hangs on the lock.
#[test]
fn a_held_installer_lock_is_a_failure_with_the_normal_wait() {
    let rig = debian("prereq-linux-locked");
    let held = InstallerLock::new(&rig.machine.lock)
        .hold()
        .expect("the lock is taken");
    rig.sink.apply(&set(&[CRUN]));
    assert_eq!(rig.calls(), calls(&["dpkg-query crun"]));
    let state = rig.state();
    assert_eq!(
        (state.status, state.reason.as_str(), state.next_try_unix),
        (
            PrerequisiteStatus::Failed,
            "the installer lock is held: another install runs on the host",
            START + FIRST_WAIT_SECS
        )
    );
    drop(held);
    rig.at(START + FIRST_WAIT_SECS);
    assert_eq!(rig.state().status, PrerequisiteStatus::Present);
    assert_eq!(rig.host().locked_at_install, [true]);
}

/// Proves an `apt-get install` that finds the package manager's lock held (another `apt-get` or
/// `dpkg` ran past apt's own wait) is a `FAILED` whose reason says so, with the normal wait.
#[test]
fn a_held_package_manager_lock_is_a_failure_that_says_so() {
    let rig = debian("prereq-linux-dpkg-lock");
    rig.host().install_code = 100;
    rig.host().install_stderr = format!("{BUSY}\n");
    rig.sink.apply(&set(&[CRUN]));
    let state = rig.state();
    assert_eq!(
        (state.status, state.reason, state.next_try_unix),
        (
            PrerequisiteStatus::Failed,
            format!(
                "the package manager's lock is held: apt-get install failed with exit code 100: {BUSY}"
            ),
            START + FIRST_WAIT_SECS
        )
    );
}

/// Proves an install that exits 0 after which the look does not find the package is a failure
/// that says so.
#[test]
fn an_install_the_look_does_not_find_after_is_a_failure() {
    let rig = debian("prereq-linux-not-after");
    rig.host().install_installs = false;
    rig.sink.apply(&set(&[CRUN]));
    assert_eq!(
        rig.calls(),
        calls(&["dpkg-query crun", "apt-get crun", "dpkg-query crun"])
    );
    let state = rig.state();
    assert_eq!(
        (state.status, state.reason.as_str()),
        (
            PrerequisiteStatus::Failed,
            "crun is not installed after apt-get install"
        )
    );
}

/// Proves a Linux group's six packages, with the Mac's name among them, are each looked at and
/// installed in the order of the set in one pass, each reported present, and the Mac's name
/// `NOT_APPLICABLE` and never looked at.
#[test]
fn every_package_of_a_linux_group_is_installed_and_the_macs_name_is_not_applicable() {
    let rig = debian("prereq-linux-group");
    let names = [
        "crun", "fuse3", "ipmitool", "nftables", "uidmap", XCODE, "xfsprogs",
    ];
    rig.sink.apply(&set(&names));
    let mut expected = Vec::new();
    for name in names.iter().filter(|name| **name != XCODE) {
        expected.extend([
            format!("dpkg-query {name}"),
            format!("apt-get {name}"),
            format!("dpkg-query {name}"),
        ]);
    }
    assert_eq!(rig.calls(), expected);
    let states: Vec<_> = rig
        .sink
        .report()
        .states
        .into_iter()
        .map(|state| (state.name, state.status))
        .collect();
    let wanted: Vec<_> = names
        .iter()
        .map(|name| {
            let status = if *name == XCODE {
                PrerequisiteStatus::NotApplicable
            } else {
                PrerequisiteStatus::Present
            };
            ((*name).to_owned(), status)
        })
        .collect();
    assert_eq!(states, wanted);
}

/// Proves a present package is looked at again an hour after its look, and one removed since is
/// installed again.
#[test]
fn a_package_removed_after_its_look_is_installed_again_at_the_next_hour() {
    let rig = debian("prereq-linux-recheck");
    rig.sink.apply(&set(&[CRUN]));
    rig.host().installed.clear();
    rig.at(START + RECHECK_SECS - 1);
    rig.sink.report();
    assert_eq!(rig.calls().len(), 3);
    rig.at(START + RECHECK_SECS);
    let state = rig.state();
    assert_eq!(rig.calls().len(), 6);
    assert_eq!(
        (state.status, state.seen_unix),
        (PrerequisiteStatus::Present, START + RECHECK_SECS)
    );
}
