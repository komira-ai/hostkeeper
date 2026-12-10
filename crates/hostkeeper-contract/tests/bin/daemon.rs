//! `hostkeeper-contract-daemon`: the daemon's test build, which `tests/daemon_heartbeat` starts
//! by path (`hostkeeper_contract::daemon_build` says what it takes and says).
//!
//! What is the daemon's own, as it ships:
//!
//! - the heartbeat loop `Links::heartbeater` makes of the daemon: the installed services it lists
//!   (`DaemonRecords`), how it observes each (`DaemonObserver`, whose `link_adapters::observation`
//!   is the daemon's mapping of an observation to the heartbeat's health), its heartbeat's
//!   encoding to JSON and to protobuf, and the choice between the two routes;
//! - the coordinator link, `HostLink`: the daemon's reach of the coordinator's name (the
//!   addresses its lookup gives, the address last reached, the config's `coordinator_ip`), the
//!   file in the state directory that keeps the address across a restart, and the mutual TLS
//!   of both routes, trusting the CA the config pins, over the pki directory;
//! - the daemon's own bounded lookup, `BackgroundLookup`, around the lookup of the name.
//!
//! What stands in for the rest of the host: the step launcher, the package store, the service
//! manager, the processes and the health URLs the observer asks (`hostkeeper-observe`'s fakes,
//! set from the host file before each beat), and the filesystem and units placement goes
//! through. The sources of the host's own facts that `cli::host_links` makes (operator keys,
//! prerequisites, maintenance, BMC, hardware health) are left out of the links, so that no beat
//! reads the machine the test runs on. The lookup of the coordinator's name, under the daemon's
//! bound, answers as the lookup file says.
//!
//! A program of the tests, outside the measured set like every file under `tests/`; the lines it
//! reads and writes are the library's, and measured there.

use std::fs;
use std::io::{self, BufRead, Write};
use std::net::SocketAddr;
use std::num::NonZeroU64;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use hostkeeper_config::daemon::DaemonConfig;
use hostkeeper_config::manifest::HostkeeperVersion;
use hostkeeper_contract::daemon_build::{
    BEAT, HostLine, Lookup, NO_FACTS, NOT_ENROLLED, Said, asked_line,
};
use hostkeeper_daemon::cli::{HostFiles, host_links};
use hostkeeper_daemon::links::{HostLink, Links};
use hostkeeper_daemon::maintenance_collect::LinuxScope;
use hostkeeper_daemon::prune::NoLockPoint;
use hostkeeper_daemon::testing::{
    FakeClock, FakePackages, NoPrune, ScriptedLauncher, repository_ports,
};
use hostkeeper_daemon::{Daemon, Dirs, NoWatchdog, Placement, Ports as DaemonPorts};
use hostkeeper_launchd::PlatformKind;
use hostkeeper_link::testing::RecordingLog;
use hostkeeper_link::{BackgroundLookup, BeatOutcome, LOOKUP_SECS, Lookup as _};
use hostkeeper_observe::fake::{
    FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager,
};
use hostkeeper_observe::{ActiveState, ExeStat, ObserveOptions, Observer};
use hostkeeper_placed::Roots;
use hostkeeper_placed::testing::{FakeUnitControl, FaultFs, Log as PlacedLog};

/// The version of the daemon under test: what the packages' `min_hostkeeper` is judged against.
const OWN: HostkeeperVersion = HostkeeperVersion {
    major: 0,
    minor: 1,
    patch: 0,
};

/// The heartbeat period `host_links` is given; the program beats only when asked.
const PERIOD: NonZeroU64 = NonZeroU64::new(60).expect("not zero");

/// The digest the running executable of a live service has, which its version is sealed with.
const RUNNING: [u8; 32] = [7; 32];

/// The process id of a unit that runs.
const PID: u32 = 4242;

/// How long the daemon's `BackgroundLookup` waits for a lookup that hangs, in place of
/// `LOOKUP_SECS`. Such a lookup does not return while the program runs, so the bound passes over
/// it however long it is; it is short only so that the suite does not wait the daemon's seconds
/// for the same outcome.
const HANG_BOUND: Duration = Duration::from_millis(100);

/// The health URL of a service the host file says serves. The observer's client is a fake, so
/// nothing connects to it.
const HEALTH_URL: &str = "http://127.0.0.1/healthz";

/// The program's flags.
struct Flags {
    root: PathBuf,
    config: PathBuf,
    lookup: PathBuf,
    asked: PathBuf,
    host: Option<PathBuf>,
}

impl Flags {
    fn parse(args: &[String]) -> Result<Flags, String> {
        let mut flags = (None, None, None, None, None);
        let mut words = args.iter();
        while let Some(flag) = words.next() {
            let value = words
                .next()
                .map(PathBuf::from)
                .ok_or_else(|| format!("{flag} takes a value"))?;
            let slot = match flag.as_str() {
                "--root" => &mut flags.0,
                "--config" => &mut flags.1,
                "--lookup" => &mut flags.2,
                "--asked" => &mut flags.3,
                "--host" => &mut flags.4,
                other => return Err(format!("no flag {other}")),
            };
            *slot = Some(value);
        }
        let need =
            |value: Option<PathBuf>, name: &str| value.ok_or_else(|| format!("{name} is required"));
        Ok(Flags {
            root: need(flags.0, "--root")?,
            config: need(flags.1, "--config")?,
            lookup: need(flags.2, "--lookup")?,
            asked: need(flags.3, "--asked")?,
            host: flags.4,
        })
    }
}

/// The lookup of the coordinator's name as the lookup file says, each lookup written to the
/// asked file.
struct Scripted {
    lookup: PathBuf,
    asked: PathBuf,
}

impl Scripted {
    /// What the lookup file says now; a file that cannot be read or says nothing known fails the
    /// lookup with its words.
    fn now(&self) -> io::Result<Lookup> {
        let line = fs::read_to_string(&self.lookup)?;
        Lookup::parse(&line).map_err(io::Error::other)
    }
}

impl hostkeeper_link::Lookup for Scripted {
    fn lookup(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        let mut asked = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.asked)?;
        writeln!(asked, "{}", asked_line(host, port))?;
        match self.now()? {
            Lookup::Answer(ip) => Ok(vec![SocketAddr::new(ip, port)]),
            Lookup::Hang => loop {
                std::thread::park();
            },
            failing => Err(io::Error::other(failing.failure().unwrap_or("no answer"))),
        }
    }
}

/// The scripted lookup behind the daemon's own `BackgroundLookup`, with the bound the lookup
/// file calls for: `LOOKUP_SECS`, as `host_lookup()` has, for a lookup that answers or fails,
/// and [`HANG_BOUND`] for one that hangs. The suite changes the file only between beats, so the
/// lookup a beat starts is the one this chose the bound for.
struct Bounded {
    script: Arc<Scripted>,
    answers: BackgroundLookup,
    hangs: BackgroundLookup,
}

impl hostkeeper_link::Lookup for Bounded {
    fn lookup(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        match self.script.now() {
            Ok(Lookup::Hang) => self.hangs.lookup(host, port),
            _ => self.answers.lookup(host, port),
        }
    }
}

/// The fakes of what the daemon observes on the host.
#[derive(Default)]
struct Fakes {
    manager: FakeServiceManager,
    process: FakeProcessProbe,
    health: FakeHealthClient,
    expected: FakeExpectedExe,
}

impl Fakes {
    /// Sets the fakes as the host file `file` says.
    fn read(&self, file: &Path) -> Result<(), String> {
        let text = fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))?;
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            match HostLine::parse(line).map_err(|e| e.to_string())? {
                HostLine::Serves {
                    service,
                    version,
                    unit,
                } => {
                    self.manager.set(&unit, ActiveState::Active, Some(PID));
                    self.process.set(
                        PID,
                        77,
                        ExeStat {
                            size: 10,
                            mtime_secs: 20,
                            mtime_nanos: 30,
                        },
                        RUNNING,
                    );
                    self.expected.seal(&service, &version, RUNNING);
                    self.health.answer(HEALTH_URL, 200);
                }
                HostLine::Stops { unit } => self.manager.set(&unit, ActiveState::Inactive, None),
            }
        }
        Ok(())
    }

    /// The daemon's ports on the host under `root`: fakes of everything privileged, and the
    /// observer over these fakes.
    fn ports(&self, root: &Path, clock: Arc<FakeClock>) -> DaemonPorts {
        let packages = root.join("packages");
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
            packages: FakePackages::new(&packages),
            clock,
            deadman_poll_secs: None,
            units: Arc::new(FakeUnitControl::new(placed_log.clone())),
            placement: Placement {
                roots: Roots::new(
                    Path::new("/placed"),
                    Path::new("/units"),
                    Path::new("/packages"),
                ),
                fs: Arc::new(FaultFs::new(root, placed_log)),
            },
            prune: Arc::new(NoPrune),
            force_lock_point: Arc::new(NoLockPoint),
            observer: Arc::new(observer),
            repository: repository_ports(&packages, root, Default::default()),
        }
    }
}

/// The files of the host under `root`, its pki directory in it.
fn files(root: &Path) -> HostFiles {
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

fn run(flags: &Flags) -> Result<(), String> {
    let text = fs::read_to_string(&flags.config)
        .map_err(|e| format!("{}: {e}", flags.config.display()))?;
    let config = DaemonConfig::parse(&text).map_err(|e| e.to_string())?;
    let root = flags.root.as_path();
    let state = root.join("state");
    let fakes = Fakes::default();
    let clock = FakeClock::new();
    let daemon = Arc::new(Daemon::new(
        config.clone(),
        Dirs {
            state: state.clone(),
            packages: root.join("packages"),
            facts: root.join("facts.json"),
        },
        fakes.ports(root, clock.clone()),
        OWN,
    ));
    let files = files(root);
    let log = Arc::new(RecordingLog::default());
    let script = Arc::new(Scripted {
        lookup: flags.lookup.clone(),
        asked: flags.asked.clone(),
    });
    let lookup = Arc::new(Bounded {
        script: script.clone(),
        answers: BackgroundLookup::new(script.clone(), Duration::from_secs(LOOKUP_SECS)),
        hangs: BackgroundLookup::new(script, HANG_BOUND),
    });
    let link = HostLink::new(config, files.pki.clone(), state, lookup, clock, log.clone());
    // The links of the shipped daemon, but for the coordinator link, which is given the
    // scripted lookup, the log, which the program prints, and the sources of the host's own
    // facts, which would read the machine the program runs on.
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
    let mut heartbeater = links.heartbeater(&daemon);

    let mut printed = 0;
    let mut out = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        let line = line.map_err(|e| format!("standard input: {e}"))?;
        if line != BEAT {
            return Err(format!("not a command: {line:?}"));
        }
        if let Some(host) = &flags.host {
            fakes.read(host)?;
        }
        let outcome = heartbeater.beat_once();
        let lines = log.lines();
        let mut said: Vec<Said> = lines[printed..].iter().cloned().map(Said::Log).collect();
        printed = lines.len();
        said.push(match outcome {
            BeatOutcome::Sent => Said::Sent,
            BeatOutcome::NotSent(why) => Said::NotSent(why.to_string()),
            BeatOutcome::NotEnrolled => Said::NotSent(NOT_ENROLLED.to_owned()),
            BeatOutcome::NoFacts => Said::NotSent(NO_FACTS.to_owned()),
        });
        for line in said {
            writeln!(out, "{line}").map_err(|e| format!("standard output: {e}"))?;
        }
        out.flush().map_err(|e| format!("standard output: {e}"))?;
    }
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let flags = match Flags::parse(&args) {
        Ok(flags) => flags,
        Err(why) => {
            eprintln!("hostkeeper-contract-daemon: {why}");
            return ExitCode::from(2);
        }
    };
    match run(&flags) {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("hostkeeper-contract-daemon: {why}");
            ExitCode::from(1)
        }
    }
}
