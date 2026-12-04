//! A host with a daemon on it: the directories, the pki directory of an enrolled host, the
//! packages it carries, and the daemon's heartbeat loop with its real coordinator link.
//!
//! What is the daemon's own, as it ships:
//!
//! - the heartbeat loop `Links::heartbeater` makes of the daemon: the installed services it lists
//!   (`DaemonRecords`), how it observes each (`DaemonObserver`, whose `link_adapters::observation`
//!   is the daemon's mapping of an observation to the heartbeat's health), its heartbeat's
//!   encoding to JSON and to protobuf, and the choice between the two routes;
//! - the coordinator link, [`HostLink`]: the daemon's reach of the coordinator's name (the
//!   addresses its lookup gives, the address last reached, the config's `coordinator_ip`), the
//!   file in the state directory that keeps the address across a restart, and the mutual TLS
//!   of both routes, trusting the CA the config pins, over the pki directory.
//!
//! What stands in for the rest of the host: the step launcher, the package store, the service
//! manager, the processes and the health URLs the observer asks (`hostkeeper-observe`'s fakes),
//! and the filesystem and units placement goes through. The sources of the host's own facts that
//! `cli::host_links` makes (operator keys, prerequisites, maintenance, BMC, hardware health) are
//! left out of the links, so that no beat reads the machine the test runs on. The lookup of the
//! coordinator's name is the test's ([`crate::resolver`]).

use std::fs;
use std::net::IpAddr;
use std::num::NonZeroU64;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_config::daemon::DaemonConfig;
use hostkeeper_config::manifest::HostkeeperVersion;
use hostkeeper_daemon::cli::{HostFiles, host_links};
use hostkeeper_daemon::coordinator_address::ADDRESS_FILE;
use hostkeeper_daemon::links::{HostLink, Links};
use hostkeeper_daemon::maintenance_collect::LinuxScope;
use hostkeeper_daemon::prune::NoLockPoint;
use hostkeeper_daemon::testing::{
    FakeClock, FakePackages, NoPrune, ScriptedLauncher, repository_ports,
};
use hostkeeper_daemon::{Daemon, Dirs, NoWatchdog, Placement, Ports as DaemonPorts};
use hostkeeper_launchd::PlatformKind;
use hostkeeper_link::testing::RecordingLog;
use hostkeeper_link::{BeatOutcome, Heartbeater, Lookup};
use hostkeeper_observe::fake::{
    FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager,
};
use hostkeeper_observe::{ActiveState, ExeStat, ObserveOptions, Observer};
use hostkeeper_placed::Roots;
use hostkeeper_placed::testing::{FakeUnitControl, FaultFs, Log as PlacedLog};
use hostkeeper_proto::hostkeeper::release::v1::{
    Hook, InstallerBounds, Manifest, StepBounds, Target,
};
use hostkeeper_testkit::Scratch;

use crate::pki::{COORDINATOR_NAME, Ca, enroll, host_leaf};

/// The version of the daemon under test: what the packages' `min_hostkeeper` is judged against.
const OWN: HostkeeperVersion = HostkeeperVersion {
    major: 0,
    minor: 1,
    patch: 0,
};

/// The heartbeat period `host_links` is given; the tests beat by hand and nothing waits for it.
const PERIOD: NonZeroU64 = NonZeroU64::new(60).expect("not zero");

/// The digest the running executable of a live service has, which its version is sealed with.
const RUNNING: [u8; 32] = [7; 32];

/// The health URL of the services the tests give one. The observer's client is a fake, so
/// nothing connects to it.
pub const HEALTH_URL: &str = "http://127.0.0.1/healthz";

/// A host: a scratch directory that is its root, an enrolled pki directory in it, and the fakes
/// of what the daemon observes.
pub struct Host {
    scratch: Scratch,
    state: PathBuf,
    packages: PathBuf,
    clock: Arc<FakeClock>,
    pin: String,
    manager: FakeServiceManager,
    process: FakeProcessProbe,
    health: FakeHealthClient,
    expected: FakeExpectedExe,
}

impl Host {
    /// A host enrolled with a certificate of `ca`, which its config pins.
    pub fn enrolled(name: &str, ca: &Ca) -> Host {
        let scratch =
            Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch dir");
        let root = scratch.path().to_path_buf();
        let state = root.join("state");
        fs::create_dir(&state).expect("the state directory");
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).expect("its mode");
        // The directory of `placed.json`, as the daemon's placement names it.
        fs::create_dir(root.join("placed")).expect("the directory of placed.json");
        enroll(&root.join("pki"), &host_leaf(ca), ca);
        Host {
            state,
            packages: root.join("packages"),
            scratch,
            clock: FakeClock::new(),
            pin: ca.sha256_hex(),
            manager: FakeServiceManager::default(),
            process: FakeProcessProbe::default(),
            health: FakeHealthClient::default(),
            expected: FakeExpectedExe::default(),
        }
    }

    /// The file of the state directory that keeps the address the coordinator was last reached
    /// at.
    pub fn address_file(&self) -> PathBuf {
        self.state.join(ADDRESS_FILE)
    }

    /// The daemon config of the host: the coordinator is [`COORDINATOR_NAME`] on `port`, and
    /// `coordinator_ip` is the address the config names beside the name, when there is one.
    pub fn config(&self, port: u16, coordinator_ip: Option<IpAddr>) -> DaemonConfig {
        let ip_line = coordinator_ip
            .map(|ip| format!("coordinator_ip = \"{ip}\"\n"))
            .unwrap_or_default();
        let text = format!(
            "coordinator = \"https://{COORDINATOR_NAME}:{port}\"\nca_sha256 = \"{}\"\n{ip_line}\
             release_channel = \"https://releases.example\"\n\n[trusted_signers]\n\
             organisation = \"komira-ai\"\nworkflow = \".github/workflows/release.yml\"\n\
             refs = [\"refs/tags/*\"]\nhosted_runner = true\n",
            self.pin
        );
        DaemonConfig::parse(&text).expect("a daemon config")
    }

    /// `service` at `version` is installed: its version directory holds the entry it was staged
    /// for, and `current` names it. The entry runs `run` and probes `health_url`, as its manifest
    /// says; a service that runs no unit and names no health URL is a configuration package.
    pub fn install(&self, service: &str, version: &str, run: &[&str], health_url: Option<&str>) {
        let dir = self.packages.join(service).join(version);
        fs::create_dir_all(&dir).expect("a version directory");
        hostkeeper_daemon::target::write(&dir, &entry(service, version, run, health_url))
            .expect("target.json");
        std::os::unix::fs::symlink(version, self.packages.join(service).join("current"))
            .expect("current");
    }

    /// `unit` runs as process 4242 of the executable `service` at `version` was sealed with, and
    /// the health URL answers 200: the observer finds the service live, confirmed and healthy.
    pub fn serves(&self, service: &str, version: &str, unit: &str) {
        self.manager.set(unit, ActiveState::Active, Some(4242));
        self.process.set(
            4242,
            77,
            ExeStat {
                size: 10,
                mtime_secs: 20,
                mtime_nanos: 30,
            },
            RUNNING,
        );
        self.expected.seal(service, version, RUNNING);
        self.health.answer(HEALTH_URL, 200);
    }

    /// `unit` is stopped: the service manager has it, inactive.
    pub fn stops(&self, unit: &str) {
        self.manager.set(unit, ActiveState::Inactive, None);
    }

    /// The daemon of this host, started: its heartbeat loop over a coordinator link that looks
    /// the coordinator's name up through `lookup`, keeping the address it reaches in the state
    /// directory. Started again over the same host, it is the daemon restarted.
    pub fn start(&self, config: DaemonConfig, lookup: Arc<dyn Lookup>) -> Beating {
        let daemon = Arc::new(Daemon::new(
            config.clone(),
            Dirs {
                state: self.state.clone(),
                packages: self.packages.clone(),
                facts: self.scratch.path().join("facts.json"),
            },
            self.ports(),
            OWN,
        ));
        let files = self.files();
        let log = Arc::new(RecordingLog::default());
        let link = HostLink::new(
            config,
            files.pki.clone(),
            self.state.clone(),
            lookup,
            self.clock.clone(),
            log.clone(),
        );
        // The links of the shipped daemon, but for the coordinator link, which is given the
        // test's lookup, the log, which the test reads, and the sources of the host's own facts,
        // which would read the machine the test runs on.
        let links = Links {
            link: Arc::new(link),
            log: log.clone(),
            identity: None,
            remote_login_probe: None,
            full_disk_access: None,
            operator_keys: None,
            prerequisites: None,
            maintenance: None,
            bmc: None,
            serial_console: None,
            health: None,
            ..host_links(
                &daemon,
                &files,
                PERIOD,
                PlatformKind::Linux,
                LinuxScope::default(),
                Box::new(NoWatchdog),
            )
        };
        Beating {
            heartbeater: links.heartbeater(&daemon),
            log,
        }
    }

    /// The files of the host, its pki directory under its root.
    fn files(&self) -> HostFiles {
        let root = self.scratch.path();
        HostFiles {
            repositories: None,
            os_root: root.join("os"),
            stores: root.join("stores.toml"),
            macos_pkg_signers: None,
            pki: root.join("pki"),
            console: None,
            managed_config: None,
            managed_stores: None,
            managed_macos_pkg: None,
        }
    }

    /// The daemon's ports on this host: fakes of everything privileged, and the observer over the
    /// fakes of the host's units, processes and health URLs.
    fn ports(&self) -> DaemonPorts {
        let placed_log = PlacedLog::new();
        let observer = Observer::new(
            hostkeeper_observe::Ports {
                manager: Box::new(self.manager.clone()),
                process: Box::new(self.process.clone()),
                health: Box::new(self.health.clone()),
                expected: Box::new(self.expected.clone()),
            },
            ObserveOptions::default(),
        );
        DaemonPorts {
            own_job: None,
            announcement: Default::default(),
            launcher: ScriptedLauncher::new(),
            packages: FakePackages::new(&self.packages),
            clock: self.clock.clone(),
            deadman_poll_secs: None,
            units: Arc::new(FakeUnitControl::new(placed_log.clone())),
            placement: Placement {
                roots: Roots::new(
                    Path::new("/placed"),
                    Path::new("/units"),
                    Path::new("/packages"),
                ),
                fs: Arc::new(FaultFs::new(self.scratch.path(), placed_log)),
            },
            prune: Arc::new(NoPrune),
            force_lock_point: Arc::new(NoLockPoint),
            observer: Arc::new(observer),
            repository: repository_ports(&self.packages, self.scratch.path(), Default::default()),
        }
    }
}

/// The entry `service` at `version` was staged for: an `apt` package with a hook, that runs
/// `run` and probes `health_url`.
fn entry(service: &str, version: &str, run: &[&str], health_url: Option<&str>) -> Target {
    Target {
        installer: "apt".to_owned(),
        digest: "ab".repeat(32),
        manifest: Some(Manifest {
            package: Some(service.to_owned()),
            hook: Some(Hook {
                command: vec![format!("/usr/lib/{service}/hostkeeper-hook")],
                timeout_secs: Some(StepBounds {
                    prepare: 600,
                    cutover: 300,
                    verify: 1000,
                    rollback: 600,
                    cleanup: 1300,
                    uninstall: None,
                }),
                verify_deadline_secs: 1600,
                ..Hook::default()
            }),
            run: run.iter().map(|unit| (*unit).to_owned()).collect(),
            health_url: health_url.map(str::to_owned),
            min_hostkeeper: "0.1.0".to_owned(),
            installer_bounds: Some(InstallerBounds {
                stage_secs: 60,
                activate_secs: 60,
                remove_secs: 60,
            }),
            ..Manifest::default()
        }),
        repository: Some("komira-stable".to_owned()),
        package_version: Some(format!("{version}-1")),
        ..Target::default()
    }
}

/// A daemon's heartbeat loop, and what it logged.
pub struct Beating {
    heartbeater: Heartbeater,
    log: Arc<RecordingLog>,
}

impl Beating {
    /// One heartbeat, sent now.
    pub fn beat(&mut self) -> BeatOutcome {
        self.heartbeater.beat_once()
    }

    /// The lines the daemon's loop and link have logged.
    pub fn lines(&self) -> Vec<String> {
        self.log.lines()
    }
}
