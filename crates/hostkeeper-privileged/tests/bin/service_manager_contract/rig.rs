//! The rig of the daemon cases: the daemon under test, started under the VM's systemd by a unit
//! made from hostkeeper's own (`packaging/linux/units/hostkeeper.service`); the coordinator's side
//! of its file link (orders written, heartbeats read, verdicts acknowledged); the a/b service's
//! `.deb`s in a signed apt repository on the VM's disk; and the witnesses the cases read: the
//! instances' states, sampled for as long as a case runs, and the service's events log.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use hostkeeper_daemon::target;
use hostkeeper_hook::Verdict;
use hostkeeper_privileged::HostError;
use hostkeeper_proto::hostkeeper::release::v1::{StepBounds, Target};
use hostkeeper_steps::record::State;
use hostkeeper_steps::{Layout, Loaded, Record, RecordStore};
use serde_json::{Value, json};

use crate::Programs;
use crate::apt::{self, File, Repo, Service};

/// Where `systemctl` is.
pub const SYSTEMCTL: &str = "/usr/bin/systemctl";
/// The directory every case makes its own directory in.
pub const BASE: &str = "/var/lib/hostkeeper-contract";
/// The slot service's state directory (`hostkeeper-slot-service`'s `STATE`).
pub const SLOT_STATE: &str = "/var/lib/hkslot";
/// The a/b service: its package and its name in orders and heartbeats.
pub const SERVICE: &str = "hkslot";
/// Its two instances, its `run` units, as tierstore's manifest lists both of its instances.
pub const UNITS: [&str; 2] = ["hkslot@a.service", "hkslot@b.service"];
/// The versions of the service the repository holds.
pub const V1: &str = "1.0.0";
pub const V2: &str = "2.0.0";
pub const V3: &str = "3.0.0";
/// The unit of the daemon under test: not hostkeeper's own name, so a guest's own hostkeeper,
/// were it there, would be neither used nor touched.
pub const DAEMON_UNIT: &str = "hkcontract-hostkeeper.service";
/// The name of the host's repository entry, and the `repository` of the service's entries.
const REPOSITORY: &str = "hkcontract";
/// The daemon's own service, whose binary directory holds the daemon under test.
const HK: &str = "hostkeeper";
/// The version the daemon under test runs as (the file-link daemon's version is the name it runs
/// from).
const DAEMON_VERSION: &str = "1.0.0";
/// hostkeeper's own unit, whose settings the daemon's unit keeps.
const REAL_UNIT: &str = include_str!("../../../../../packaging/linux/units/hostkeeper.service");
/// The features the coordinator advertises in every reply, as a coordinator of this release
/// does: `forced-v1` among them, without which the daemon refuses a force.
const ADVERTISED: &[&str] = &[
    "abort-v1",
    "clear-record-v1",
    "deferred-v1",
    "forced-v1",
    "halt-v1",
    "heartbeat-v2",
    "install-v1",
    "order-v1",
    "target-v1",
    "verdict-acks-v1",
];
/// The daemon config: every key the loader requires. Nothing reads its addresses: the file link
/// replaces what would.
const CONFIG: &str = r#"coordinator = "https://coordinator.example"
ca_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
release_channel = "https://releases.example"

[trusted_signers]
organisation = "komira-ai"
workflow = ".github/workflows/release.yml"
refs = ["refs/tags/*"]
hosted_runner = true
"#;
/// The most looks a wait makes before it fails the case, and the pause between two: a bound for a
/// daemon that never gets there, not a timing the case asserts on.
const LOOKS: u32 = 6000;
const POLL: Duration = Duration::from_millis(100);
/// The pause between two samples of the instances' states: the pace of the sampler.
const SAMPLE_EVERY: Duration = Duration::from_millis(20);
/// The unit states in which an instance's process may run: anything but `inactive` and `failed`.
const UP: &[&str] = &["active", "activating", "deactivating", "reloading"];

/// Why the host may not run `case`, checked before anything is changed: the case runs as root, in
/// a fresh VM whose service manager is systemd (the module of the program says why). `None` when
/// it may.
pub fn refusal(case: &str) -> Option<String> {
    // The library's check of the privileged tests decides root and systemd; only the wording of
    // a refusal for not being root is this program's, which no workflow runs.
    let root = rustix::process::geteuid().is_root();
    let systemd = Path::new(hostkeeper_privileged::SYSTEMD_RUNTIME_DIR);
    match hostkeeper_privileged::check_host(root, systemd) {
        Ok(()) => {}
        Err(HostError::NotRoot) => {
            return Some("it runs only as root (effective uid 0), in a throwaway VM".to_owned());
        }
        Err(e) => return Some(e.to_string()),
    }
    // A VM, never a workstation's root shell: `systemd-detect-virt --vm` exits 0 only in a
    // virtual machine.
    let vm = Command::new("systemd-detect-virt")
        .args(["--vm", "--quiet"])
        .status()
        .is_ok_and(|status| status.success());
    if !vm {
        return Some("it runs only in a throwaway VM (systemd-detect-virt --vm)".to_owned());
    }
    [PathBuf::from(SLOT_STATE), Path::new(BASE).join(case)]
        .into_iter()
        .find(|used| used.exists())
        .map(|used| {
            format!(
                "{} is there already: the contract runs once, in a throwaway VM",
                used.display()
            )
        })
}

/// What `systemctl is-system-running` answers while systemd is still starting the system.
const STARTING: &[&str] = &["initializing", "starting"];

/// The first check of every case: systemd, the VM's PID 1, has finished starting the system and
/// answers `systemctl is-system-running` with `running`, so no unit of the VM failed. Looks while
/// it answers that it is still starting, at most [`LOOKS`] times; fails the case with any other
/// answer.
pub fn system_running() {
    let mut said = String::new();
    wait_until("systemd finishes starting the VM", || {
        // It exits non-zero for every answer but `running`, so its answer is read, not its status.
        let out = Command::new(SYSTEMCTL)
            .arg("is-system-running")
            .output()
            .unwrap_or_else(|e| panic!("run {SYSTEMCTL} is-system-running: {e}"));
        said = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        !STARTING.contains(&said.as_str())
    });
    assert_eq!(
        said, "running",
        "{SYSTEMCTL} is-system-running: the VM's systemd is not `running`"
    );
}

/// Looks with `done` until it holds, at most [`LOOKS`] times; fails the case naming `what`.
#[track_caller]
pub fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    for _ in 0..LOOKS {
        if done() {
            return;
        }
        thread::sleep(POLL);
    }
    panic!("{what}: not reached in {LOOKS} looks");
}

/// Runs `program` with `args`, which must exit 0, and gives its standard output.
pub fn run_ok(program: &str, args: &[&str]) -> String {
    let out = Command::new(program)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("run {program} {args:?}: {e}"));
    assert!(
        out.status.success(),
        "{program} {args:?} ended with {}: {}{}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// The property `name` of `unit`, as `systemctl show` prints it.
pub fn property(unit: &str, name: &str) -> String {
    run_ok(SYSTEMCTL, &["show", "--value", "-p", name, unit])
        .trim()
        .to_owned()
}

/// Makes the directory `path` and its parents, mode `mode`.
pub fn dir(path: &Path, mode: u32) {
    fs::create_dir_all(path).unwrap_or_else(|e| panic!("make {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("its mode");
}

/// Writes `bytes` at `path`, mode `mode`.
pub fn file(path: &Path, bytes: &[u8], mode: u32) {
    fs::write(path, bytes).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("its mode");
}

/// `path` as a word of a unit file: a path of plain characters, which `ExecStart=` reads back as
/// itself.
fn plain(path: &Path) -> String {
    let text = path.to_str().expect("a UTF-8 path").to_owned();
    assert!(
        text.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/._+-".contains(&b)),
        "{text:?} is not a plain path"
    );
    text
}

/// The version of `package` dpkg has installed whole, `None` when it has none.
pub fn dpkg_version(package: &str) -> Option<String> {
    let out = Command::new("dpkg-query")
        .args(["-W", "-f=${Version}\t${db:Status-Abbrev}\n", package])
        .output()
        .expect("run dpkg-query");
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    let (version, status) = text.trim_end().split_once('\t')?;
    // The abbreviation is the wanted state, the state and the error: `ii ` is installed.
    (status.as_bytes().get(1) == Some(&b'i')).then(|| version.to_owned())
}

/// The unit of the daemon under test: hostkeeper's own, its `ExecStart=` the file-link daemon of
/// the binary directory `bin` with the case's directories, and its description the contract's.
/// Fails when hostkeeper's own `ExecStart=` has a flag this rig does not place.
fn daemon_unit(
    bin: &Path,
    fixture_flags: &[String],
    dirs: &[(&str, &Path)],
    facts: &Path,
) -> String {
    let mut out = String::new();
    for line in REAL_UNIT.lines() {
        if line.starts_with("Description=") {
            out.push_str(
                "Description=hostkeeper service-manager contract: the daemon under test\n",
            );
            continue;
        }
        let Some(command) = line.strip_prefix("ExecStart=") else {
            out.push_str(line);
            out.push('\n');
            continue;
        };
        let words: Vec<&str> = command.split_whitespace().collect();
        assert_eq!(
            words.get(1),
            Some(&"daemon"),
            "hostkeeper's unit runs `daemon`"
        );
        let mut exec = vec![plain(&bin.join("current"))];
        exec.extend(fixture_flags.iter().cloned());
        exec.push("daemon".to_owned());
        let mut rest = words[2..].iter();
        while let Some(flag) = rest.next() {
            if *flag == "--notify-systemd" {
                exec.push((*flag).to_owned());
                continue;
            }
            let Some((_, ours)) = dirs.iter().find(|(name, _)| name == flag) else {
                panic!("hostkeeper's unit has a flag the contract does not place: {flag}");
            };
            assert!(
                rest.next().is_some(),
                "{flag} has a value in hostkeeper's unit"
            );
            exec.push((*flag).to_owned());
            exec.push(plain(ours));
        }
        exec.push("--facts-file".to_owned());
        exec.push(plain(facts));
        exec.extend(["--heartbeat-secs", "1"].map(str::to_owned));
        out.push_str(&format!("ExecStart={}\n", exec.join(" ")));
    }
    out
}

/// The files of the a/b service's `.deb` at `version`: the slot service as its program and its
/// hook, the template unit of its instances, and its version in a file of its own.
fn slot_files(slot: &Path, version: &str) -> Vec<File> {
    let program = fs::read(slot).unwrap_or_else(|e| panic!("read {}: {e}", slot.display()));
    // `ExecStop=` is the instance's drain, which the case holds as long as it says; the stop's
    // bound is past any hold, so systemd never cuts a drain short.
    let template = "[Unit]\nDescription=hostkeeper service-manager contract: slot %i\n\n\
                    [Service]\nType=exec\nExecStart=/usr/bin/hkslot serve %i\n\
                    ExecStop=/usr/bin/hkslot drain %i\nTimeoutStopSec=900\n";
    vec![
        File::new("usr/bin/hkslot", program.clone(), 0o755),
        File::new("usr/lib/hkslot/hostkeeper-hook", program, 0o755),
        File::new("usr/lib/systemd/system/hkslot@.service", template, 0o644),
        File::new("usr/share/hkslot/version", version, 0o644),
    ]
}

/// One sample of the two instances' unit states.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Sample {
    pub a: String,
    pub b: String,
}

impl Sample {
    /// Takes one sample.
    fn take() -> Sample {
        let out = run_ok(
            SYSTEMCTL,
            &["show", "-p", "ActiveState", UNITS[0], UNITS[1]],
        );
        let mut states = out
            .lines()
            .filter_map(|line| line.strip_prefix("ActiveState="))
            .map(str::to_owned);
        Sample {
            a: states.next().unwrap_or_default(),
            b: states.next().unwrap_or_default(),
        }
    }

    /// How many instances may run a process in this sample.
    pub fn up(&self) -> usize {
        [&self.a, &self.b]
            .iter()
            .filter(|state| UP.contains(&state.as_str()))
            .count()
    }
}

/// The instances' states, sampled on a thread of their own from [`Sampler::start`] until
/// [`Sampler::stop`].
pub struct Sampler {
    stop: Arc<AtomicBool>,
    thread: JoinHandle<Vec<Sample>>,
}

impl Sampler {
    pub fn start() -> Sampler {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&stop);
        let thread = thread::spawn(move || {
            let mut samples = Vec::new();
            while !flag.load(Ordering::SeqCst) {
                samples.push(Sample::take());
                thread::sleep(SAMPLE_EVERY);
            }
            samples.push(Sample::take());
            samples
        });
        Sampler { stop, thread }
    }

    /// Ends the sampling and gives every sample, in order, the last taken after the call.
    pub fn stop(self) -> Vec<Sample> {
        self.stop.store(true, Ordering::SeqCst);
        self.thread.join().expect("the sampler")
    }
}

/// Fails the case when a sample had both instances up, naming the first.
#[track_caller]
pub fn never_both_up(samples: &[Sample], when: &str) {
    assert!(!samples.is_empty(), "{when}: no sample was taken");
    if let Some((i, both)) = samples.iter().enumerate().find(|(_, s)| s.up() == 2) {
        panic!(
            "{when}: sample {i} of {} had both instances up: {both:?}\n{}",
            samples.len(),
            events().join("\n")
        );
    }
}

/// The slot service's events log, one line each.
pub fn events() -> Vec<String> {
    fs::read_to_string(Path::new(SLOT_STATE).join("events"))
        .unwrap_or_default()
        .lines()
        .map(str::to_owned)
        .collect()
}

/// Whether the slot service wrote the file `name` into its state directory.
pub fn slot_wrote(name: &str) -> bool {
    Path::new(SLOT_STATE).join(name).exists()
}

/// Writes the slot service's file `name` (a gate, `serving`).
pub fn slot_write(name: &str, text: &str) {
    let state = Path::new(SLOT_STATE);
    let tmp = state.join(format!(".{name}.tmp"));
    file(&tmp, text.as_bytes(), 0o644);
    fs::rename(&tmp, state.join(name)).expect("place the slot service's file");
}

/// The rig of one daemon case.
pub struct Rig {
    base: PathBuf,
    /// The repository of the service's `.deb`s; kept for as long as the case runs.
    repo: Repo,
    entries: BTreeMap<&'static str, Target>,
    acks: Vec<Value>,
}

impl Rig {
    /// The rig of `case`: the service's three versions published, the daemon set up and started,
    /// its unit ready (its start returns once the daemon told systemd it is).
    pub fn start(programs: &Programs, case: &str) -> Rig {
        dir(Path::new(BASE), 0o755);
        let base = Path::new(BASE).join(case);
        dir(&base, 0o755);
        dir(Path::new(SLOT_STATE), 0o755);
        let mut repo = Repo::new(&base, REPOSITORY);
        let mut entries = BTreeMap::new();
        for version in [V1, V2, V3] {
            let published = repo.publish(SERVICE, version, &slot_files(&programs.slot, version));
            entries.insert(version, slot_entry(&published));
        }
        let rig = Rig {
            base,
            repo,
            entries,
            acks: Vec::new(),
        };
        rig.make_daemon(programs);
        rig.answer();
        run_ok(SYSTEMCTL, &["start", DAEMON_UNIT]);
        rig
    }

    fn fixture(&self) -> PathBuf {
        self.base.join("fixture")
    }

    fn state(&self) -> PathBuf {
        self.base.join("state")
    }

    fn packages(&self) -> PathBuf {
        self.base.join("packages")
    }

    /// Everything the daemon's unit needs before its start, and the unit linked.
    fn make_daemon(&self, programs: &Programs) {
        let (state, packages, fixture) = (self.state(), self.packages(), self.fixture());
        let config = self.base.join("hostkeeper.toml");
        dir(&state.join(HK), 0o700);
        dir(&packages, 0o755);
        for sub in ["link", "units", "placed", "root"] {
            dir(&fixture.join(sub), 0o755);
        }
        self.repo
            .install_entry_in(&fixture.join("repositories"), REPOSITORY);
        file(&config, CONFIG.as_bytes(), 0o644);
        let bin = state.join(HK).join("bin");
        let layout = Layout::new(&bin);
        layout
            .stage(DAEMON_VERSION, &programs.daemon)
            .expect("stage the daemon");
        layout.switch(DAEMON_VERSION).expect("switch to it");
        let flags = vec![
            "--fixture-dir".to_owned(),
            plain(&fixture),
            "--fixture-own-unit".to_owned(),
            DAEMON_UNIT.to_owned(),
        ];
        let facts = self.base.join("facts.json");
        let dirs: &[(&str, &Path)] = &[
            ("--config", &config),
            ("--state-dir", &state),
            ("--packages-dir", &packages),
        ];
        let unit = self.base.join(DAEMON_UNIT);
        file(
            &unit,
            daemon_unit(&bin, &flags, dirs, &facts).as_bytes(),
            0o644,
        );
        run_ok(SYSTEMCTL, &["link", &plain(&unit)]);
        run_ok(SYSTEMCTL, &["daemon-reload"]);
    }

    /// Writes `answer.json`: the advertised features and the verdicts acknowledged so far.
    fn answer(&self) {
        let link = self.fixture().join("link");
        let answer = json!({ "features": ADVERTISED, "acks": self.acks });
        file(
            &link.join("answer.json.tmp"),
            answer.to_string().as_bytes(),
            0o644,
        );
        fs::rename(link.join("answer.json.tmp"), link.join("answer.json")).expect("the answer");
    }

    /// Orders `verb` (`install`, `update` or `force`) of the service at `version`, as order `id`
    /// try 1, in every reply from now on.
    pub fn order(&self, id: &str, verb: &str, version: &str) {
        let entry = &self.entries[version];
        let entry_json = target::to_json(entry).expect("the entry as JSON");
        let order = json!({
            "id": id,
            "try": 1,
            "verb": verb,
            "service": SERVICE,
            "version": version,
            "digest": entry.digest,
            "entry": serde_json::from_slice::<Value>(&entry_json).expect("the entry's JSON"),
        });
        let link = self.fixture().join("link");
        file(
            &link.join("order.json.tmp"),
            order.to_string().as_bytes(),
            0o644,
        );
        fs::rename(link.join("order.json.tmp"), link.join("order.json")).expect("the order");
    }

    /// No order in the replies from now on.
    pub fn no_order(&self) {
        match fs::remove_file(self.fixture().join("link/order.json")) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => panic!("remove the order: {e}"),
            _ => {}
        }
    }

    /// Every heartbeat the daemon sent so far, oldest first.
    pub fn beats(&self) -> Vec<Value> {
        let text = fs::read_to_string(self.fixture().join("link/beats.jsonl")).unwrap_or_default();
        text.lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    }

    /// Waits until the daemon has sent `more` heartbeats past the `seen` it had sent.
    pub fn beats_past(&self, seen: usize, more: usize) {
        wait_until(&format!("{more} heartbeats past {seen}"), || {
            self.check_daemon();
            self.beats().len() >= seen + more
        });
    }

    /// The verdict the heartbeats reported for order `id`: the service's `last_update`.
    pub fn verdict(&self, id: &str) -> Option<Value> {
        self.beats().into_iter().rev().find_map(|beat| {
            beat["services"]
                .as_array()?
                .iter()
                .filter(|service| service["name"] == SERVICE)
                .map(|service| service["last_update"].clone())
                .find(|result| result["order_id"] == id)
        })
    }

    /// Waits for the verdict of order `id`, takes its order away, acknowledges the verdict as the
    /// coordinator does, and gives it.
    pub fn settle(&mut self, id: &str) -> Value {
        let mut found = None;
        wait_until(&format!("the verdict of order {id}"), || {
            self.check_daemon();
            found = self.verdict(id);
            found.is_some()
        });
        let verdict = found.expect("a verdict");
        self.no_order();
        self.acks
            .push(json!({ "service": SERVICE, "order_id": id, "try": 1 }));
        self.answer();
        verdict
    }

    /// [`Rig::settle`], failing the case unless the verdict is a success.
    #[track_caller]
    pub fn succeeded(&mut self, id: &str) {
        let verdict = self.settle(id);
        assert_eq!(
            verdict["outcome"],
            "succeeded",
            "order {id}: {verdict}\n{}",
            self.journal()
        );
    }

    /// Fails at once when the daemon's unit failed: systemd gave up on it.
    pub fn check_daemon(&self) {
        assert_ne!(
            property(DAEMON_UNIT, "ActiveState"),
            "failed",
            "the daemon's unit failed\n{}",
            self.journal()
        );
    }

    /// The daemon's journal, for a failure's message.
    pub fn journal(&self) -> String {
        run_ok("journalctl", &["--no-pager", "--unit", DAEMON_UNIT])
    }

    /// The service's step record, when there is one.
    pub fn record(&self) -> Option<Record> {
        match RecordStore::new(&self.state().join(SERVICE)).load() {
            Ok(Loaded::Current(record)) => Some(*record),
            Ok(_) => None,
            Err(e) => panic!("the step record of {SERVICE} cannot be read: {e}"),
        }
    }

    /// Fails the case unless the service's step record is absent or finished: no update of it is
    /// left half done.
    #[track_caller]
    pub fn record_clean(&self, when: &str) {
        if let Some(record) = self.record() {
            assert!(
                matches!(record.state, State::Finished { .. }),
                "{when}: the step record is left {:?} at {:?} of {}",
                record.state,
                record.step,
                record.target_version
            );
        }
    }

    /// Fails the case unless the service's step record is a finished success at `version`.
    #[track_caller]
    pub fn record_succeeded(&self, version: &str) {
        let record = self.record().expect("a step record");
        assert_eq!(record.target_version, version, "the record's version");
        assert!(
            matches!(
                record.state,
                State::Finished {
                    verdict: Verdict::Succeeded { .. },
                    ..
                }
            ),
            "the record of {version} is {:?}",
            record.state
        );
    }

    /// The version `current` of the service's package directory names.
    pub fn current(&self) -> Option<String> {
        fs::read_link(self.packages().join(SERVICE).join("current"))
            .ok()
            .map(|link| link.to_string_lossy().into_owned())
    }

    /// The service installed at [`V1`] by an `install` order, then `@b` serving and `@a` idle:
    /// the state of a tierstore host between two rollouts. The rig puts the instances so itself
    /// (the install's own start of them is not what the cases check).
    pub fn serving_b(&mut self) {
        slot_write("serving", "b");
        self.order("install-1", "install", V1);
        self.succeeded("install-1");
        assert_eq!(dpkg_version(SERVICE).as_deref(), Some(V1), "the install");
        run_ok(SYSTEMCTL, &["stop", UNITS[0]]);
        run_ok(SYSTEMCTL, &["start", UNITS[1]]);
        assert_eq!(
            Sample::take(),
            Sample {
                a: "inactive".to_owned(),
                b: "active".to_owned()
            },
            "@b serves and @a is idle"
        );
    }
}

/// The entry of the a/b service's `.deb` `published`, shaped as tierstore's: both instances as
/// `run` units, the program's hook, and the boot step `restore`.
fn slot_entry(published: &apt::Published) -> Target {
    let service = Service {
        repository: REPOSITORY.to_owned(),
        run: UNITS.map(str::to_owned).to_vec(),
        hook_command: vec!["/usr/lib/hkslot/hostkeeper-hook".to_owned()],
        boot: Some("restore".to_owned()),
        steps: StepBounds {
            prepare: 900,
            cutover: 900,
            verify: 300,
            rollback: 900,
            cleanup: 300,
            ..StepBounds::default()
        },
        verify_deadline_secs: 1200,
    };
    apt::entry(&service, published)
}
