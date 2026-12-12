//! A host with a daemon on it: the directories, the pki directory of an enrolled host, the
//! packages it carries, what its units do, and the daemon under test started on it.
//!
//! The daemon under test is a program taken by path (role `daemon`, [`crate::programs`]),
//! started as a process of its own: the daemon's test build
//! (`hostkeeper_contract::daemon_build` says what it takes and says), its heartbeat loop and
//! real coordinator link over fakes of the host under it. The host's directories are files of
//! the test's scratch directory, which the test writes as a host's would be (the enrolled pki
//! generation, each installed package's `target.json` and `current`) and the daemon reads and
//! writes as it would on a host (the address file of its state directory). What the host's units
//! do is the host file, which the daemon reads before each beat; the lookup of the coordinator's
//! name is the test's ([`crate::resolver`]). Each beat is asked for by the test, and nothing
//! waits for the heartbeat period.

use std::fs;
use std::io::Write;
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use hostkeeper_contract::daemon_build::{BEAT, HostLine, Said};
use hostkeeper_daemon::coordinator_address::ADDRESS_FILE;
use hostkeeper_proto::hostkeeper::release::v1::{
    Hook, InstallerBounds, Manifest, StepBounds, Target,
};
use hostkeeper_testkit::Scratch;

use crate::child::Child;
use crate::pki::{COORDINATOR_NAME, Ca, enroll, host_leaf};
use crate::programs;
use crate::resolver::Resolver;

/// The health URL of the services the tests give one, which a unit the host file says serves
/// answers 200 at. The daemon's observer asks a fake, so nothing connects to it.
pub const HEALTH_URL: &str = "http://127.0.0.1/healthz";

/// A host: a scratch directory that is its root, an enrolled pki directory in it, and the host
/// file of what its units do.
pub struct Host {
    scratch: Scratch,
    state: PathBuf,
    packages: PathBuf,
    pin: String,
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
        fs::write(root.join("host"), "").expect("the host file");
        Host {
            state,
            packages: root.join("packages"),
            scratch,
            pin: ca.sha256_hex(),
        }
    }

    /// The host's root directory.
    pub fn root(&self) -> &Path {
        self.scratch.path()
    }

    /// The file of the state directory that keeps the address the coordinator was last reached
    /// at.
    pub fn address_file(&self) -> PathBuf {
        self.state.join(ADDRESS_FILE)
    }

    /// The daemon config of the host, as `hostkeeper.toml` holds it: the coordinator is
    /// [`COORDINATOR_NAME`] on `port`, and `coordinator_ip` is the address the config names
    /// beside the name, when there is one.
    pub fn config(&self, port: u16, coordinator_ip: Option<IpAddr>) -> String {
        let ip_line = coordinator_ip
            .map(|ip| format!("coordinator_ip = \"{ip}\"\n"))
            .unwrap_or_default();
        format!(
            "coordinator = \"https://{COORDINATOR_NAME}:{port}\"\nca_sha256 = \"{}\"\n{ip_line}\
             release_channel = \"https://releases.example\"\n\n[trusted_signers]\n\
             organisation = \"komira-ai\"\nworkflow = \".github/workflows/release.yml\"\n\
             refs = [\"refs/tags/*\"]\nhosted_runner = true\n",
            self.pin
        )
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

    /// `unit` runs the executable `service` at `version` was sealed with, and the health URL
    /// answers 200: the observer finds the service live, confirmed and healthy.
    pub fn serves(&self, service: &str, version: &str, unit: &str) {
        self.says(&HostLine::Serves {
            service: service.to_owned(),
            version: version.to_owned(),
            unit: unit.to_owned(),
        });
    }

    /// `unit` is stopped: the service manager has it, inactive.
    pub fn stops(&self, unit: &str) {
        self.says(&HostLine::Stops {
            unit: unit.to_owned(),
        });
    }

    /// Adds `line` to the host file.
    fn says(&self, line: &HostLine) {
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(self.scratch.path().join("host"))
            .expect("the host file");
        writeln!(file, "{line}").expect("a line of the host file");
    }

    /// The daemon under test, started on this host with the daemon config `config`, looking the
    /// coordinator's name up through `resolver`. Started again over the same host, it is the
    /// daemon restarted.
    pub fn start(&self, config: &str, resolver: &Resolver) -> Beating {
        self.start_program(config, resolver, &programs::under_test("daemon"))
    }

    /// [`Host::start`] of the program at `program`.
    pub fn start_program(&self, config: &str, resolver: &Resolver, program: &Path) -> Beating {
        let root = self.scratch.path();
        let config_file = root.join("hostkeeper.toml");
        fs::write(&config_file, config).expect("the daemon config");
        let path = |path: &Path| path.display().to_string();
        let args = vec![
            "--root".to_owned(),
            path(root),
            "--config".to_owned(),
            path(&config_file),
            "--lookup".to_owned(),
            path(&resolver.lookup_file()),
            "--asked".to_owned(),
            path(&resolver.asked_file()),
            "--host".to_owned(),
            path(&root.join("host")),
        ];
        Beating {
            child: Child::start("daemon", program, &args, root),
            program: program.to_owned(),
            lines: Vec::new(),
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

/// What one heartbeat of the daemon under test came to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Beat {
    /// Sent, and the reply was taken.
    Sent,
    /// Not sent, with the daemon's words for why.
    NotSent(String),
}

/// The daemon under test, running, and the lines it logged.
pub struct Beating {
    child: Child,
    program: PathBuf,
    lines: Vec<String>,
}

impl Beating {
    /// One heartbeat, sent now: the daemon is asked for it and answers once it is done.
    pub fn beat(&mut self) -> Beat {
        self.child.send(BEAT);
        loop {
            let line = self.child.line();
            match Said::parse(&line).unwrap_or_else(|why| panic!("{why}")) {
                Said::Log(text) => self.lines.push(text),
                Said::Sent => return Beat::Sent,
                Said::NotSent(why) => return Beat::NotSent(why),
            }
        }
    }

    /// The lines the daemon's loop and link have logged.
    pub fn lines(&self) -> Vec<String> {
        self.lines.clone()
    }

    /// The program under test this daemon runs.
    pub fn program(&self) -> &Path {
        &self.program
    }

    /// The process id of the daemon.
    pub fn pid(&self) -> u32 {
        self.child.pid()
    }
}
