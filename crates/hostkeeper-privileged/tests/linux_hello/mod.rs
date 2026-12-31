//! hello's Linux package installed, updated and rolled back end to end, as root, under the real
//! systemd of the host: the real coordinator (in process) orders each version by its `apt` entry
//! and the real daemon (the program under test of the role `daemon`, under a `Type=notify` unit)
//! stages the `.deb` from a signed apt repository the test builds on disk, installs it with apt and
//! runs hello's hook in step units (the rig is `tests/e2e/`, the one of
//! `tests/tierstore_shaped.rs`). Two test files run these three scenarios, each with its own build
//! of hello ([`Hello`]): `tests/hello_linux.rs` the Rust one, as root on a CI host, and
//! `tests/hello_vm.rs` the Mojo one (`examples/hello/mojo`), as root in a VM of the build farm.
//! Both make the same checks with the same failure messages, since both are this code.
//!
//! The package has the shape of hello's released `.deb`
//! (`crates/xtask/src/release/native/hello.rs`, `examples/hello/package/deb/`): the program at
//! `usr/lib/hello/hello` (mode 0755), the units `hello@a.service` and `hello@b.service` as plain
//! files of `usr/lib/systemd/system/` (each runs only while the hook's marker
//! `<record_dir>/slots/<slot>` exists), and the hook command `/usr/lib/hello/hello update-hook`.
//! The program is the program under test of the role `hello` (`shared/programs.rs`: by default the
//! test build `hello-e2e`, which serves the version of the file `usr/lib/hello/version` that the
//! test's `.deb` also carries), and, for a program that loads libraries from beside it (a Mojo
//! program's run path is `$ORIGIN/lib`), the files of its `lib` directory at `usr/lib/hello/lib/`.
//! The port and the record directory are params of the entry, so the test owns both; the unit names
//! are the hook's, fixed by its code. The failing build is the version `<version>-fail-ready`,
//! whose units start the server with `--fail-ready`, so `GET /readyz` answers 503 and hello's
//! `verify` fails with the reason `not_ready`.
//!
//! A test refuses to run on a host that has hello's units, program or package, and removes what it
//! installed when it ends, failed or not. The tests run one at a time (`--test-threads=1`). Every
//! wait is a bounded count of tries of an explicit state; nothing is asserted about time.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{self, Command, Stdio};

use crate::e2e::aptrepo::{self, AptRepo, Deb, File, REGISTRY_NAME, Service};
use crate::e2e::coordinator::CoordinatorHandle;
use crate::e2e::host_root::{DaemonUnit, HostRoot, is_active, systemctl};
use crate::e2e::scenario::{CONFIG_TAIL, COORDINATED, LOCAL};
use crate::e2e::{HOST_ID, HeldPort, REPOSITORY_NAME, ROLE, http_get, programs, wait_for};
use hostkeeper_proto::hostkeeper::release::v1::{Param, StepBounds, Target, param};
use hostkeeper_steps::record::RECORD_FILE;
use serde_json::Value;

/// The service, which is also its package, its program's directory and the stem of its units.
const SERVICE: &str = "hello";
/// The two slots an update alternates between; the unit of slot `s` is `hello@<s>.service`.
const SLOTS: [&str; 2] = ["a", "b"];
/// Where the package installs the program, and the hook command's program.
const PROGRAM: &str = "/usr/lib/hello/hello";
/// Where the package installs the file that says the version the program serves.
const VERSION_FILE: &str = "/usr/lib/hello/version";
/// Where the package installs its units.
const UNIT_DIR: &str = "/usr/lib/systemd/system";
/// The directory `multi-user.target`'s links to enabled units are in.
const WANTS_DIR: &str = "/etc/systemd/system/multi-user.target.wants";

/// The first release.
const V1: &str = "1.0.0";
/// A good update.
const V2: &str = "1.1.0";
/// The failing build of a release: its server is never ready.
const V3: &str = "1.2.0-fail-ready";

/// The build of hello a test installs: its program and, for a program that loads libraries from
/// beside it, the directory `lib` of those libraries.
pub struct Hello {
    /// The program, which the package installs at [`PROGRAM`].
    pub program: PathBuf,
    /// The directory of libraries the package installs at `usr/lib/hello/lib/`, file by file.
    pub lib: Option<PathBuf>,
}

impl Hello {
    /// The program under test of the role `hello` (`shared/programs.rs`), with no libraries.
    pub fn under_test() -> Hello {
        Hello {
            program: PathBuf::from(programs::under_test("hello")),
            lib: None,
        }
    }

    /// The files of the package that are hello's build: the program (mode 0755) and every file
    /// below `lib`, links followed, at its path below `usr/lib/hello/lib/` (mode 0755 when it has
    /// an execute bit, else 0644).
    fn files(&self) -> Vec<File> {
        let program = fs::read(&self.program).unwrap_or_else(|e| {
            panic!(
                "the program under test hello {}: {e}",
                self.program.display()
            )
        });
        let mut files = vec![File::new("usr/lib/hello/hello", program, 0o755)];
        if let Some(lib) = &self.lib {
            let mut found = Vec::new();
            walk(lib, Path::new(""), &mut found);
            assert!(!found.is_empty(), "{} holds no library", lib.display());
            for rel in found {
                let path = lib.join(&rel);
                let bytes = fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
                let executable = fs::metadata(&path)
                    .unwrap_or_else(|e| panic!("{}: {e}", path.display()))
                    .permissions()
                    .mode()
                    & 0o111
                    != 0;
                let mode = if executable { 0o755 } else { 0o644 };
                files.push(File::new(
                    &format!("usr/lib/hello/lib/{}", rel.display()),
                    bytes,
                    mode,
                ));
            }
        }
        files
    }
}

/// The paths, relative to `root`, of every file below `root.join(rel)`, links followed, sorted.
fn walk(root: &Path, rel: &Path, found: &mut Vec<PathBuf>) {
    let dir = root.join(rel);
    let mut names: Vec<_> = fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("{}: {e}", dir.display()))
        .map(|entry| {
            entry
                .unwrap_or_else(|e| panic!("{}: {e}", dir.display()))
                .file_name()
        })
        .collect();
    names.sort();
    for name in names {
        let rel = rel.join(name);
        if root.join(&rel).is_dir() {
            walk(root, &rel, found);
        } else {
            found.push(rel);
        }
    }
}

/// The unit of `slot`.
fn unit(slot: &str) -> String {
    format!("{SERVICE}@{slot}.service")
}

/// The text of the unit file of `slot` in the package, as `hello.rs` of xtask writes it for the
/// port `port` and the record directory `record_dir`, `--fail-ready` for the failing build.
fn unit_text(slot: &str, port: u16, record_dir: &Path, fail_ready: bool) -> String {
    let flag = if fail_ready { " --fail-ready" } else { "" };
    format!(
        "[Unit]\n\
         Description={SERVICE}, the example service of hostkeeper (slot {slot})\n\
         ConditionPathExists={record_dir}/slots/{slot}\n\
         \n\
         [Service]\n\
         ExecStart={PROGRAM} --port {port}{flag}\n\
         DynamicUser=yes\n\
         Restart=on-failure\n\
         \n\
         [Install]\n\
         WantedBy=multi-user.target\n",
        record_dir = record_dir.display(),
    )
}

/// The fixed places of the host hello's package and units are at: a host that has any of them is
/// not one this test may use.
fn places() -> Vec<PathBuf> {
    let mut places = vec![PathBuf::from(PROGRAM), PathBuf::from(VERSION_FILE)];
    places.extend(SLOTS.map(|slot| Path::new(UNIT_DIR).join(unit(slot))));
    places
}

/// The version of the package `hello` dpkg has fully installed; `None` when it has none.
fn dpkg_version() -> Option<String> {
    let shown = Command::new("dpkg-query")
        .args(["-W", "-f=${Version}\t${db:Status-Abbrev}\n", SERVICE])
        .stdin(Stdio::null())
        .output()
        .expect("run dpkg-query");
    if !shown.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&shown.stdout).into_owned();
    let (version, status) = text.trim_end().split_once('\t')?;
    // The abbreviation is the wanted state, the state and the error: `hi ` is installed and held.
    (status.as_bytes().get(1) == Some(&b'i')).then(|| version.to_owned())
}

/// Refuses, by panicking with the reason, a host that already has hello.
fn refuse_a_host_that_has_hello() {
    for place in places() {
        assert!(
            fs::symlink_metadata(&place).is_err(),
            "{} is on the host: this test refuses to run where hello is installed",
            place.display()
        );
    }
    assert_eq!(
        dpkg_version(),
        None,
        "dpkg has a package hello: this test refuses to run where hello is installed"
    );
}

/// Takes hello off the host when the test ends: its units stopped, its package unheld and purged,
/// the links that enabled its units removed.
struct HelloOnHost;

impl Drop for HelloOnHost {
    fn drop(&mut self) {
        let _ = systemctl(&["stop", &format!("{SERVICE}@*.service")]);
        let _ = Command::new("/usr/bin/apt-mark")
            .args(["unhold", SERVICE])
            .stdin(Stdio::null())
            .output();
        // A purge that fails leaves hello for the next test to refuse, so its reason is said here.
        match Command::new("/usr/bin/dpkg")
            .args(["--purge", SERVICE])
            .stdin(Stdio::null())
            .output()
        {
            Ok(out) if out.status.success() => {}
            Ok(out) => eprintln!(
                "hello's rig: dpkg --purge {SERVICE}: {}: {}",
                out.status,
                String::from_utf8_lossy(&out.stderr).trim()
            ),
            Err(e) => eprintln!("hello's rig: dpkg --purge {SERVICE}: {e}"),
        }
        for slot in SLOTS {
            let _ = fs::remove_file(Path::new(WANTS_DIR).join(unit(slot)));
        }
        for place in places() {
            let _ = fs::remove_file(place);
        }
        let _ = systemctl(&["daemon-reload"]);
        let _ = systemctl(&["reset-failed"]);
    }
}

/// The rig of one test. The fields are dropped in this order: the daemon (its unit stopped), hello
/// taken off the host, the coordinator and the repository, the host root, and the port last.
struct Rig {
    daemon: DaemonUnit,
    _hello: HelloOnHost,
    coordinator: CoordinatorHandle,
    _repo: AptRepo,
    host: HostRoot,
    /// The entry that orders each version, by version.
    entries: BTreeMap<&'static str, Target>,
    record_dir: PathBuf,
    port: u16,
    _held: HeldPort,
}

/// A failed test's view of the coordinator, printed while it still runs.
impl Drop for Rig {
    fn drop(&mut self) {
        if !std::thread::panicking() {
            return;
        }
        eprintln!(
            "the coordinator's view when the test failed:\nreleases status:\n{}\nstep record:\n{:#?}\n",
            self.coordinator.status_text(SERVICE),
            self.step_record(),
        );
    }
}

impl Rig {
    /// hello's step record, as the daemon last wrote it; `None` when there is none. (The rig's
    /// `HostRoot::step_record` reads its fixture service's, not hello's.)
    fn step_record(&self) -> Option<Value> {
        let bytes = fs::read(self.host.state().join(SERVICE).join(RECORD_FILE)).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// The host refused if it has hello, then the rig up: the three versions built into a signed
    /// repository, the coordinator, the daemon enrolled and approved. Nothing is installed.
    fn start(tag: &str, under_test: &Hello) -> Rig {
        refuse_a_host_that_has_hello();
        let host = HostRoot::new(tag);
        let hello = HelloOnHost;
        let repo = AptRepo::new(host.base(), "hello-fixture");
        host.install_repository(&repo);
        let held = HeldPort::new();
        let port = held.port();
        let record_dir = host.records().join(SERVICE);
        let program_files = under_test.files();

        let mut entries = BTreeMap::new();
        for version in [V1, V2, V3] {
            let fail_ready = version == V3;
            let mut files = program_files.clone();
            files.push(File::new(
                "usr/lib/hello/version",
                format!("{version}\n"),
                0o644,
            ));
            for slot in SLOTS {
                files.push(File::new(
                    &format!("usr/lib/systemd/system/{}", unit(slot)),
                    unit_text(slot, port, &record_dir, fail_ready),
                    0o644,
                ));
            }
            let published = repo.publish(&Deb {
                package: SERVICE.to_owned(),
                version: version.to_owned(),
                files,
            });
            let entry = aptrepo::entry(&service(port, &record_dir), &published);
            entries.insert(version, entry);
        }

        let coordinator = CoordinatorHandle::start(&host.base().join("coordinator"), SERVICE, ROLE);
        coordinator.put_repository(repo.registry_entry(REGISTRY_NAME));
        host.write_config(&format!(
            "coordinator = \"{}\"\nca_sha256 = \"{}\"\n{CONFIG_TAIL}",
            coordinator.heartbeat_url(),
            coordinator.ca_sha256(),
        ));
        let daemon = host.start_daemon(&format!("hostkeeper-ci-{tag}-{}-daemon", process::id()));
        coordinator.approve_enrollment(HOST_ID);
        Rig {
            daemon,
            _hello: hello,
            coordinator,
            _repo: repo,
            host,
            entries,
            record_dir,
            port,
            _held: held,
        }
    }

    /// [`Rig::start`], then `V1` installed by the coordinator's order: the host converged on it
    /// and slot `a` serving it.
    fn installed(tag: &str, hello: &Hello) -> Rig {
        let rig = Rig::start(tag, hello);
        rig.order(V1);
        rig.wait_converged(V1);
        rig.wait_serving("a", V1);
        rig
    }

    /// Sets the desired version to `version` by targets alone, as CI's set of a release whose
    /// entries are all native does: the one `apt` entry of its package for this host's platform.
    fn order(&self, version: &str) {
        let entry = self.entries[version].clone();
        self.coordinator
            .set_desired_targets_alone(SERVICE, version, aptrepo::targets(entry));
    }

    /// The test host as `releases status` lists it, `Null` before its first heartbeat.
    fn host_row(&self) -> Value {
        self.coordinator.status(SERVICE)["hosts"]
            .as_array()
            .and_then(|hosts| hosts.iter().find(|host| host["nodeId"] == HOST_ID))
            .cloned()
            .unwrap_or(Value::Null)
    }

    /// What the host's last heartbeat said of its last update of hello.
    fn last_update(&self) -> Value {
        self.host_row()["beat"]["lastUpdate"].clone()
    }

    /// Waits until the coordinator reports hello converged on `version`, the host running it.
    fn wait_converged(&self, version: &str) {
        wait_for(
            &format!("the coordinator reports the host converged on {version}"),
            COORDINATED,
            || {
                let convergence = self.coordinator.converge(SERVICE);
                convergence["state"] == "CONVERGENCE_STATE_CONVERGED"
                    && convergence["desired"] == version
                    && self.host_row()["beat"]["version"] == version
            },
        );
    }

    /// The target of the link `name` (`current`, `previous`) of hello's package directory.
    fn link(&self, name: &str) -> Option<String> {
        fs::read_link(self.host.packages().join(SERVICE).join(name))
            .ok()
            .map(|target| target.to_string_lossy().into_owned())
    }

    /// What the server on the port answers to `GET <path>`: its status and body.
    fn get(&self, path: &str) -> Option<(u16, String)> {
        http_get(self.port, path)
    }

    /// Waits until the unit of `serving` is active and the other slot's is not, and the server
    /// answers `/version` with `version` and `/readyz` with 200.
    fn wait_serving(&self, serving: &str, version: &str) {
        let idle = if serving == "a" { "b" } else { "a" };
        wait_for(
            &format!("{} alone serves {version}", unit(serving)),
            LOCAL,
            || {
                let answers = self
                    .get("/version")
                    .is_some_and(|(status, body)| status == 200 && body.trim() == version);
                let ready = self.get("/readyz").is_some_and(|(status, _)| status == 200);
                answers && ready && is_active(&unit(serving)) && !is_active(&unit(idle))
            },
        );
    }

    /// The package of `version` is the one dpkg has installed, its program is a file of mode 0755,
    /// and each slot's unit file is the package's text (the failing build's for `V3`).
    fn assert_installed(&self, version: &str) {
        assert_eq!(dpkg_version().as_deref(), Some(version));
        let mode = fs::metadata(PROGRAM)
            .expect("the program is installed")
            .permissions()
            .mode();
        assert_eq!(mode & 0o7777, 0o755, "the program is executable by all");
        assert_eq!(
            fs::read_to_string(VERSION_FILE).expect("the version file"),
            format!("{version}\n")
        );
        for slot in SLOTS {
            let path = Path::new(UNIT_DIR).join(unit(slot));
            assert_eq!(
                fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display())),
                unit_text(slot, self.port, &self.record_dir, version == V3),
                "{} is the unit of the package",
                path.display()
            );
        }
    }
}

/// What the manifest of hello's `apt` entry says (`examples/hello/package/linux/manifest.toml`),
/// for the port `port` and the record directory `record_dir`.
fn service(port: u16, record_dir: &Path) -> Service {
    let text = aptrepo::text(record_dir.to_str().expect("a UTF-8 path"));
    Service {
        repository: REPOSITORY_NAME.to_owned(),
        run: SLOTS.map(unit).to_vec(),
        health_url: Some(format!("http://127.0.0.1:{port}/readyz")),
        params: [
            ("units".to_owned(), aptrepo::text("systemd")),
            (
                "port".to_owned(),
                Param {
                    value: Some(param::Value::Integer(i64::from(port))),
                },
            ),
            ("record_dir".to_owned(), text),
        ]
        .into_iter()
        .collect(),
        hook_command: vec![PROGRAM.to_owned(), "update-hook".to_owned()],
        steps: StepBounds {
            prepare: 30,
            cutover: 60,
            verify: 30,
            rollback: 60,
            cleanup: 30,
            uninstall: Some(60),
        },
        verify_deadline_secs: 120,
    }
}

/// Proves: hello's `.deb` ordered through the coordinator is installed by the real daemon with the
/// shape of the released package: dpkg has `1.0.0`, the program is at `/usr/lib/hello/hello` with
/// mode 0755, both slots' units are the package's files, `current` is `1.0.0`, and slot `a`
/// alone serves `/version` as `1.0.0` with `/readyz` 200 on the port the entry's params name.
///
/// Catches: a hook command, params or unit text of hello's package the daemon cannot run (the
/// install converges with nothing serving), a program installed with the wrong mode, and an
/// install that starts both slots.
pub fn installs_and_slot_a_serves_the_installed_version(hello: &Hello, tag: &str) {
    let rig = Rig::start(tag, hello);
    assert!(
        fs::symlink_metadata(PROGRAM).is_err(),
        "nothing of hello is installed before the order"
    );
    assert_eq!(
        rig.get("/version"),
        None,
        "nothing answers before the order"
    );
    rig.order(V1);
    rig.wait_converged(V1);
    rig.wait_serving("a", V1);

    rig.assert_installed(V1);
    assert_eq!(rig.link("current").as_deref(), Some(V1));
    assert!(!rig.record_dir.join("slots").join("b").exists());
}

/// Proves: an update from `1.0.0` to `1.1.0` runs hello's hook: the host converges on `1.1.0`,
/// `current` is `1.1.0` and `previous` `1.0.0`, dpkg has `1.1.0`, and slot `b` alone now serves
/// `/version` as `1.1.0` while slot `a` is stopped.
///
/// Catches: an update whose hook does not start the idle slot or does not stop the serving one
/// (both or neither serve), and a package switch that leaves the old version serving.
pub fn updates_to_the_second_version_on_the_other_slot(hello: &Hello, tag: &str) {
    let rig = Rig::installed(tag, hello);
    rig.order(V2);
    rig.wait_converged(V2);
    rig.wait_serving("b", V2);

    rig.assert_installed(V2);
    assert_eq!(rig.link("current").as_deref(), Some(V2));
    assert_eq!(rig.link("previous").as_deref(), Some(V1));
}

/// Proves: an update to the failing build (`1.2.0-fail-ready`, whose server answers `/readyz` with
/// 503) is rolled back by the daemon: the host reports the update failed in `gate_release`, class
/// `release`, reason `not_ready`, the step record holds that verdict, `current` is `1.1.0` again,
/// dpkg and the unit files are `1.1.0`'s, slot `b` serves `1.1.0` and is ready, slot `a` is
/// stopped, and the coordinator marks the failing build bad and wants `1.1.0`.
///
/// Catches: a `verify` that passes a server that is not ready, a rollback that leaves the failing
/// build installed or its slot running, and a failure reported with another reason.
pub fn update_to_the_failing_build_is_rolled_back(hello: &Hello, tag: &str) {
    let rig = Rig::installed(tag, hello);
    rig.order(V2);
    rig.wait_converged(V2);
    rig.wait_serving("b", V2);

    rig.order(V3);
    wait_for("the host reports an end of the update", COORDINATED, || {
        let update = rig.last_update();
        update["target"] == V3 && update["outcome"] != Value::Null
    });
    let update = rig.last_update();
    assert_eq!(update["outcome"], "OUTCOME_FAILED", "{update}");
    assert_eq!(update["phase"], "FAILURE_PHASE_GATE_RELEASE", "{update}");
    assert_eq!(update["class"], "FAILURE_CLASS_RELEASE", "{update}");
    assert_eq!(update["reason"], "not_ready", "{update}");
    let record = rig.step_record();
    let record = record.expect("the step record of the update");
    let failed = &record["state"]["verdict"]["Failed"];
    assert_eq!(record["target_version"], V3, "{record}");
    assert_eq!(failed["phase"], "gate_release", "{record}");
    assert_eq!(failed["class"], "release", "{record}");

    rig.wait_serving("b", V2);
    rig.assert_installed(V2);
    assert_eq!(rig.link("current").as_deref(), Some(V2));
    assert!(
        rig.daemon.is_active(),
        "the daemon runs through the rollback"
    );
    wait_for(
        "the coordinator marks the failing build bad and wants 1.1.0",
        COORDINATED,
        || {
            let status = rig.coordinator.status(SERVICE);
            let bad = status["marks"]["bad"]
                .as_array()
                .is_some_and(|bad| bad.iter().any(|version| version == V3));
            bad && status["desired"]["version"] == V2
        },
    );
    rig.wait_converged(V2);
}
