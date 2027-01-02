//! How the daemon observes its own service, `hostkeeper`: through the unit or launchd job it
//! runs as, which the platform's adapters name, and its version confirmed against the file of
//! that version in the binary directory its unit starts `current` of.
//!
//! The Mac's set is the real one (`Adapters::macos`: `launchctl print` read by the launchd service
//! manager, the process read by the launchd process probe), over a fake `launchctl` and a fake
//! pid lookup that names a scratch file; the Linux set's service manager is a fake.

mod support;

use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_config::names::ServiceName;
use hostkeeper_daemon::adapters::Adapters;
use hostkeeper_daemon::adapters::MAIN_UNIT;
use hostkeeper_daemon::cli::{DEFAULT_LAUNCHD_UNLOAD_SECS, Unwired};
use hostkeeper_daemon::link_adapters::observation;
use hostkeeper_daemon::observer::{OwnService, STATUS_DEADLINE, SealedExe, observe, observer_with};
use hostkeeper_daemon::selfupdate::binary_dir;
use hostkeeper_daemon::testing::FakeClock;
use hostkeeper_launchd::launchctl::print_args;
use hostkeeper_launchd::{
    FakeLaunchctl, Label, LaunchctlOutput, PidInfo, PidInfoError, Platform, UnloadWait,
};
use hostkeeper_link::Liveness as LinkLiveness;
use hostkeeper_observe::proc::digest_open_file;
use hostkeeper_observe::{
    ActiveState, Current, ExeStat, ExpectedExe, Observation, ServiceInput, ServiceState,
    VersionView, beat_health,
};
use hostkeeper_proto::hostkeeper::agent::v1::Health;
use hostkeeper_steps::Layout;
use support::{OWN, Rig, d};

/// The service of hostkeeper itself.
const HK: &str = "hostkeeper";
/// The version the host runs.
const RUNS: &str = "0.1.134";
/// The version before it, which a fallback puts back.
const BEFORE: &str = "0.1.132";
/// The pid of the daemon's job.
const PID: u32 = 500;

fn hk() -> ServiceName {
    ServiceName::new(HK).expect("a service name")
}

/// The daemon's job.
fn job() -> String {
    Label::daemon().to_string()
}

/// A pid lookup whose one process runs `path`, as `proc_pidpath` and its mapped image name it.
struct RunsFile(PathBuf);

impl PidInfo for RunsFile {
    fn path(&self, _pid: u32) -> Result<PathBuf, PidInfoError> {
        Ok(self.0.clone())
    }

    fn start_time(&self, _pid: u32) -> Result<u64, PidInfoError> {
        Ok(41)
    }

    fn image(&self, pid: u32) -> Result<(u64, u64), PidInfoError> {
        let meta = fs::metadata(&self.0).map_err(|e| PidInfoError {
            pid,
            why: e.to_string(),
        })?;
        Ok((meta.dev(), meta.ino()))
    }
}

/// What `launchctl print system/<label>` says of a job in `state`, with `extra` lines.
fn printed(label: &str, state: &str, extra: &str) -> LaunchctlOutput {
    LaunchctlOutput::success(&format!(
        "system/{label} = {{\n\tstate = {state}\n{extra}}}\n"
    ))
}

/// The wait for the unload of the Mac's unit control, which these tests never stop a job through.
fn unload() -> UnloadWait {
    UnloadWait {
        clock: FakeClock::new(),
        bound_secs: DEFAULT_LAUNCHD_UNLOAD_SECS,
    }
}

/// A Mac host: hostkeeper's package of `version` installed and sealed with no `[units]` (as the
/// macOS package is), the binary directory holding `staged`, each with its own bytes and switched
/// to in turn, and its `current` naming `version` when it is one of them (the last of `staged`
/// otherwise).
fn mac_host(name: &str, version: &str, staged: &[&str]) -> Rig {
    let rig = Rig::new(name);
    rig.running(HK, version);
    rig.store.seal(HK, version, &d());
    let layout = Layout::new(&binary_dir(&rig.state));
    for one in staged {
        let file = rig.scratch.path().join(format!("binary-{one}"));
        fs::write(&file, format!("#!hostkeeper {one}\n")).expect("a binary");
        layout.stage(one, &file).expect("staged");
        layout.switch(one).expect("current");
    }
    if staged.contains(&version) {
        layout.switch(version).expect("current");
    }
    rig
}

/// The observer of a Mac whose `launchctl print` of the daemon's job answers `print` and whose
/// daemon process runs `exe`, built from the macOS adapters as the daemon's start builds it.
fn mac_observer(rig: &Rig, print: LaunchctlOutput, exe: &Path) -> hostkeeper_observe::Observer {
    let platform = Platform {
        unit_dir: rig.scratch.path().to_path_buf(),
        ..Platform::macos()
    };
    let launchctl = FakeLaunchctl::new();
    let asked = FakeLaunchctl::new();
    asked.always(&print_args(&Label::daemon()), Ok(print));
    let adapters = Adapters::macos(
        &platform,
        Arc::new(Unwired),
        launchctl,
        unload(),
        asked,
        FakeLaunchctl::new(),
        RunsFile(exe.to_path_buf()),
    )
    .expect("the macOS set");
    assert_eq!(adapters.own_unit, job());
    observer_with(
        adapters.manager,
        adapters.process,
        &rig.packages,
        OWN,
        &OwnService {
            unit: adapters.own_unit,
            binary_dir: binary_dir(&rig.state),
        },
    )
}

fn version_file(rig: &Rig, version: &str) -> PathBuf {
    Layout::new(&binary_dir(&rig.state)).version_path(version)
}

fn of_hk(rig: &Rig, observer: &hostkeeper_observe::Observer) -> Observation {
    observe(
        observer,
        &rig.packages,
        &binary_dir(&rig.state),
        &OWN,
        &hk(),
    )
    .expect("hostkeeper is observed")
}

/// Catches the farm's Mac reporting its own service `unmonitored`, at no version, unhealthy: the
/// macOS package of hostkeeper names no `[units] run` (the installer pkg places the daemon's
/// launchd job), so the observer asked launchd nothing. Through the macOS adapters, the daemon
/// observes its job `dev.hostkeeper.hostkeeper` as the service `hostkeeper`: live, at the version
/// `current` names, confirmed by the executable the job's process runs (the binary directory's
/// file of that version), and healthy, as the heartbeat reports it.
#[test]
fn a_mac_daemon_observes_its_own_launchd_job_live_healthy_and_at_its_version() {
    let rig = mac_host("own-mac-live", RUNS, &[BEFORE, RUNS]);
    let running = printed(&job(), "running", &format!("\tpid = {PID}\n"));
    let observer = mac_observer(&rig, running, &version_file(&rig, RUNS));

    let seen = of_hk(&rig, &observer);
    assert_eq!(
        (
            seen.state.clone(),
            seen.version.clone(),
            seen.reason_token()
        ),
        (
            ServiceState::Live,
            VersionView::Recorded {
                version: RUNS.to_owned(),
                confirmed: true,
            },
            None
        )
    );
    assert_eq!(beat_health(&seen), (Health::Healthy, Some(RUNS.to_owned())));
    let beat = observation(&seen);
    assert_eq!(
        (
            beat.liveness,
            beat.version.as_ref().map(|v| v.as_str()),
            beat.health
        ),
        (
            LinkLiveness::Running,
            Some(RUNS),
            hostkeeper_link::Health::Healthy
        )
    );
}

/// Catches the daemon's own job read as live, or healthy, when it is not, a version confirmed
/// that the job does not run, and a fallback reported as a mismatch for as long as the package
/// names the version that fell back: a job launchd has loaded but is not running (its last exit
/// code is 1) is stopped; one launchd has not loaded is absent; a job whose process runs another file
/// than the one `current` of the binary directory names (the moment between the switch and the
/// restart) is `version_mismatch` and unhealthy; once a fallback put the previous binary back,
/// the job is live, healthy and confirmed at that previous version; and one whose version has no
/// file in the binary directory is live and healthy at an unconfirmed version, as a service
/// whose executable the daemon cannot find.
#[test]
fn the_daemons_own_job_is_stopped_absent_or_mismatched_as_launchd_and_its_process_say() {
    let rig = mac_host("own-mac-states", RUNS, &[BEFORE, RUNS]);
    let exe = version_file(&rig, RUNS);

    let stopped = printed(&job(), "not running", "\tlast exit code = 1\n");
    let seen = of_hk(&rig, &mac_observer(&rig, stopped, &exe));
    assert_eq!(seen.state, ServiceState::Stopped);
    assert_eq!(beat_health(&seen).0, Health::Unhealthy);

    let absent = LaunchctlOutput {
        code: Some(113),
        stdout: Vec::new(),
        stderr: b"Could not find service\n".to_vec(),
    };
    let seen = of_hk(&rig, &mac_observer(&rig, absent, &exe));
    assert_eq!(seen.state, ServiceState::Absent);

    let running = printed(&job(), "running", &format!("\tpid = {PID}\n"));
    let seen = of_hk(
        &rig,
        &mac_observer(&rig, running.clone(), &version_file(&rig, BEFORE)),
    );
    assert_eq!(
        (seen.state.clone(), seen.reason_token()),
        (ServiceState::Live, Some("version_mismatch"))
    );
    assert!(
        matches!(seen.version, VersionView::Mismatch { .. }),
        "{seen:?}"
    );
    assert_eq!(beat_health(&seen).0, Health::Unhealthy);

    // The previous binary is back (the hand-over fell back, or an operator put it there): the
    // package still names the version that fell back, the binary directory's `current` the one
    // the job runs, which is what is reported.
    Layout::new(&binary_dir(&rig.state))
        .switch(BEFORE)
        .expect("the previous binary back");
    let seen = of_hk(
        &rig,
        &mac_observer(&rig, running.clone(), &version_file(&rig, BEFORE)),
    );
    assert_eq!(
        (
            seen.state.clone(),
            seen.version.clone(),
            seen.reason_token()
        ),
        (
            ServiceState::Live,
            VersionView::Recorded {
                version: BEFORE.to_owned(),
                confirmed: true,
            },
            None
        )
    );
    assert_eq!(beat_health(&seen).0, Health::Healthy);

    // No binary directory: the package's version, which no file confirms.
    let unstaged = mac_host("own-mac-unstaged", RUNS, &[]);
    let elsewhere = unstaged.scratch.path().join("hostkeeper");
    fs::write(&elsewhere, "a binary the pkg put elsewhere").expect("a binary");
    let seen = of_hk(&unstaged, &mac_observer(&unstaged, running, &elsewhere));
    assert_eq!(
        (seen.state.clone(), seen.reason_token()),
        (ServiceState::Live, Some("version_unconfirmed"))
    );
    assert_eq!(beat_health(&seen).0, Health::Healthy);
}

/// Catches the daemon's own unit given to another service, or put in place of the units a
/// package names: a service with no `[units] run` other than `hostkeeper` stays unmonitored, and
/// asks launchd nothing; a hostkeeper package that names its unit (the Linux package's
/// `hostkeeper.service`) is observed through that unit.
#[test]
fn only_hostkeeper_with_no_unit_of_its_own_is_observed_through_the_daemons_job() {
    let rig = mac_host("own-mac-others", RUNS, &[RUNS]);
    rig.running("web", "1.0.0");
    let platform = Platform {
        unit_dir: rig.scratch.path().to_path_buf(),
        ..Platform::macos()
    };
    let asked = FakeLaunchctl::new();
    let adapters = Adapters::macos(
        &platform,
        Arc::new(Unwired),
        FakeLaunchctl::new(),
        unload(),
        asked.clone(),
        FakeLaunchctl::new(),
        RunsFile(version_file(&rig, RUNS)),
    )
    .expect("the macOS set");
    let observer = observer_with(
        adapters.manager,
        adapters.process,
        &rig.packages,
        OWN,
        &OwnService {
            unit: adapters.own_unit,
            binary_dir: binary_dir(&rig.state),
        },
    );
    let web = ServiceName::new("web").expect("a name");
    let seen = observe(
        &observer,
        &rig.packages,
        &binary_dir(&rig.state),
        &OWN,
        &web,
    )
    .expect("observed");
    assert_eq!(seen.state, ServiceState::Unmonitored);
    assert_eq!(asked.calls(), Vec::<Vec<String>>::new());

    let named = ServiceInput {
        service: HK.to_owned(),
        current: Some(Current {
            run: vec!["dev.hostkeeper.other".to_owned()],
            health_url: None,
        }),
        recorded_version: Some(RUNS.to_owned()),
    };
    observer.observe(&named, STATUS_DEADLINE);
    let other = Label::parse("dev.hostkeeper.other").expect("a label");
    // The fake answers nothing, so the round ends at the first read: of the package's unit,
    // never of the daemon's job.
    assert_eq!(asked.calls(), vec![print_args(&other)]);
}

/// Catches a Linux daemon that cannot confirm the version of its own unit: `hostkeeper.service`
/// starts `bin/current` of the binary directory, which is not under the package's `current`, so
/// its version was never confirmed. The executable of a version of hostkeeper is the binary
/// directory's file of it, whether or not that version's package is installed; one with no file
/// there has none, and without the binary directory hostkeeper's is found through its unit as
/// any service's. The Linux observer, over a fake systemd, confirms the daemon's version
/// through `hostkeeper.service`.
#[test]
fn the_sealed_executable_of_hostkeeper_is_its_file_in_the_binary_directory() {
    let rig = mac_host("own-linux-sealed", RUNS, &[RUNS]);
    let exe = SealedExe::new(&rig.packages, OWN).with_binary_dir(&binary_dir(&rig.state));
    let file = fs::File::open(version_file(&rig, RUNS)).expect("the binary");
    let digest = digest_open_file(&file).expect("its digest");
    assert_eq!(exe.digest(HK, RUNS), Some(digest));
    // No package of it, and its file in the binary directory: the file's digest.
    let before = rig.scratch.path().join("before");
    fs::write(&before, "before").expect("a binary");
    Layout::new(&binary_dir(&rig.state))
        .stage(BEFORE, &before)
        .expect("staged");
    let file = fs::File::open(version_file(&rig, BEFORE)).expect("the binary");
    let staged = digest_open_file(&file).expect("its digest");
    assert_eq!(exe.digest(HK, BEFORE), Some(staged));
    // A runnable directory (docs/design/mojo-hostkeeper.md, step H33): its program's digest, not
    // the directory's.
    let lib = rig.scratch.path().join("liba.dylib");
    fs::write(&lib, "a library").expect("a library");
    let program = rig.scratch.path().join("program");
    fs::write(&program, "a program").expect("a program");
    let layout = Layout::new(&binary_dir(&rig.state));
    layout
        .stage_runnable("0.1.300", &program, &[lib])
        .expect("staged");
    let file = fs::File::open(layout.version_path("0.1.300").join("hostkeeper")).expect("it");
    let runnable = digest_open_file(&file).expect("its digest");
    assert_eq!(exe.digest(HK, "0.1.300"), Some(runnable));
    // Its package sealed, and no file of it in the binary directory: none.
    rig.stage(HK, "0.1.200");
    rig.store.seal(HK, "0.1.200", &d());
    assert_eq!(exe.digest(HK, "0.1.200"), None);
    // A version that is no plain name: none.
    assert_eq!(exe.digest(HK, "../bin"), None);
    // Without the binary directory, hostkeeper's version is found through its unit as any
    // other's, and the macOS package has none.
    let plain = SealedExe::new(&rig.packages, OWN);
    assert_eq!(plain.digest(HK, RUNS), None);

    let observer = observer_with(
        Box::new(rig.manager.clone()),
        Box::new(rig.process.clone()),
        &rig.packages,
        OWN,
        &OwnService {
            unit: MAIN_UNIT.to_owned(),
            binary_dir: binary_dir(&rig.state),
        },
    );
    rig.manager.set(MAIN_UNIT, ActiveState::Active, Some(PID));
    let stat = ExeStat {
        size: 1,
        mtime_secs: 2,
        mtime_nanos: 3,
    };
    rig.process.set(PID, 41, stat, digest);
    let seen = of_hk(&rig, &observer);
    assert_eq!(
        (seen.state.clone(), seen.reason_token()),
        (ServiceState::Live, None)
    );
    assert_eq!(
        seen.version,
        VersionView::Recorded {
            version: RUNS.to_owned(),
            confirmed: true,
        },
        "{seen:?}"
    );
}
