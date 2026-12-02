//! The stateful fake launchd: the jobs it holds, what each `launchctl` command does to them, the
//! text it prints (read by the real parser), the fates that end a run, and the real unit control
//! over it. The unit directory is a scratch one.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_launchd::launchctl::{
    EXIT_NOT_LOADED, JobState, JobStatus, bootout_args, bootstrap_args, enable_args,
    kickstart_args, parse_disabled, print, print_args, print_disabled_args,
};
use hostkeeper_launchd::{
    Ending, FakeLaunchd, Label, Launchctl, LaunchctlError, LaunchdUnitControl, UnloadWait,
};
use hostkeeper_placed::unit_control::UnitControl;
use hostkeeper_steps::{BootId, BootIdError, Clock};
use hostkeeper_testkit::Scratch;

const WEB: &str = "dev.hostkeeper.web-main";
const DB: &str = "dev.hostkeeper.db";

fn label(name: &str) -> Label {
    Label::parse(name).expect("a label")
}

fn plist(name: &str) -> PathBuf {
    PathBuf::from(format!("/units/{name}.plist"))
}

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| (*w).to_owned()).collect()
}

fn code_of(launchd: &FakeLaunchd, command: Vec<String>) -> Option<i32> {
    launchd.run(&command).expect("an exit").code
}

fn status(launchd: &FakeLaunchd, name: &str) -> JobStatus {
    print(launchd, &label(name)).expect("a print")
}

fn state(launchd: &FakeLaunchd, name: &str) -> Option<JobState> {
    match status(launchd, name) {
        JobStatus::NotLoaded => None,
        JobStatus::Loaded(info) => Some(info.state),
    }
}

#[test]
fn a_job_that_is_not_loaded_prints_as_not_loaded() {
    let launchd = FakeLaunchd::new();
    assert_eq!(status(&launchd, WEB), JobStatus::NotLoaded);
    assert_eq!(
        code_of(&launchd, print_args(&label(WEB))),
        Some(EXIT_NOT_LOADED)
    );
    assert_eq!(launchd.job(WEB), None);
}

#[test]
fn bootstrap_loads_and_starts_a_job_and_print_reads_its_state() {
    let launchd = FakeLaunchd::new();
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(WEB))), Some(0));
    let JobStatus::Loaded(info) = status(&launchd, WEB) else {
        panic!("the job is loaded");
    };
    assert_eq!(info.state, JobState::Running);
    assert!(info.pid.is_some());
    assert_eq!(info.runs, Some(1));
    assert_eq!(info.last_exit_status, None);
    let job = launchd.job(WEB).expect("the job");
    assert_eq!((job.plist, job.running, job.runs), (plist(WEB), true, 1));
}

#[test]
fn each_run_has_its_own_process_id() {
    let launchd = FakeLaunchd::new();
    for name in [WEB, DB] {
        launchd.run(&bootstrap_args(&plist(name))).expect("an exit");
    }
    let pid = |name: &str| match status(&launchd, name) {
        JobStatus::Loaded(info) => info.pid,
        JobStatus::NotLoaded => None,
    };
    assert!(pid(WEB).is_some());
    assert_ne!(pid(WEB), pid(DB));
}

#[test]
fn bootstrap_of_a_loaded_job_fails_and_leaves_it() {
    let launchd = FakeLaunchd::new();
    launchd.preload(WEB, &plist(WEB), true);
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(WEB))), Some(37));
    assert_eq!(launchd.job(WEB).expect("the job").runs, 1);
}

#[test]
fn a_bootstrap_that_is_scripted_to_fail_loads_nothing() {
    let launchd = FakeLaunchd::new();
    launchd.fail_bootstrap(WEB);
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(WEB))), Some(5));
    assert_eq!(launchd.job(WEB), None);
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(DB))), Some(0));
}

#[test]
fn a_disabled_job_is_not_bootstrapped_until_it_is_enabled() {
    let launchd = FakeLaunchd::new();
    launchd
        .run(&args(&["disable", &format!("system/{WEB}")]))
        .expect("an exit");
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(WEB))), Some(5));
    assert_eq!(launchd.job(WEB), None);
    assert_eq!(code_of(&launchd, enable_args(&label(WEB))), Some(0));
    assert_eq!(code_of(&launchd, bootstrap_args(&plist(WEB))), Some(0));
    assert!(launchd.job(WEB).expect("the job").running);
}

#[test]
fn print_disabled_lists_each_label_marked_either_way() {
    let launchd = FakeLaunchd::new();
    launchd
        .run(&args(&["disable", &format!("system/{WEB}")]))
        .expect("an exit");
    launchd.run(&enable_args(&label(DB))).expect("an exit");
    let out = launchd.run(&print_disabled_args()).expect("an exit");
    let text = String::from_utf8(out.stdout).expect("text");
    let marks = parse_disabled(&text);
    assert_eq!(marks.get(WEB), Some(&true));
    assert_eq!(marks.get(DB), Some(&false));
    assert_eq!(marks.len(), 2);
}

#[test]
fn a_job_loaded_without_run_at_load_waits_for_a_kickstart() {
    let launchd = FakeLaunchd::new();
    launchd.idle_on_load(WEB);
    launchd.run(&bootstrap_args(&plist(WEB))).expect("an exit");
    let job = launchd.job(WEB).expect("the job");
    assert_eq!((job.running, job.runs), (false, 0));
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    assert_eq!(code_of(&launchd, kickstart_args(&label(WEB))), Some(0));
    let job = launchd.job(WEB).expect("the job");
    assert_eq!((job.running, job.runs), (true, 1));
}

#[test]
fn kickstart_without_kill_leaves_a_running_job_and_with_kill_restarts_it() {
    let launchd = FakeLaunchd::new();
    launchd.preload(WEB, &plist(WEB), true);
    launchd.run(&kickstart_args(&label(WEB))).expect("an exit");
    assert_eq!(launchd.job(WEB).expect("the job").runs, 1);
    let restart = args(&["kickstart", "-k", &format!("system/{WEB}")]);
    assert_eq!(code_of(&launchd, restart), Some(0));
    assert_eq!(launchd.job(WEB).expect("the job").runs, 2);
}

#[test]
fn kickstart_of_a_job_that_is_not_loaded_fails() {
    let launchd = FakeLaunchd::new();
    assert_eq!(
        code_of(&launchd, kickstart_args(&label(WEB))),
        Some(EXIT_NOT_LOADED)
    );
}

#[test]
fn bootout_unloads_a_job_and_fails_for_one_that_is_not_loaded() {
    let launchd = FakeLaunchd::new();
    launchd.preload(WEB, &plist(WEB), true);
    assert_eq!(code_of(&launchd, bootout_args(&label(WEB))), Some(0));
    assert_eq!(launchd.job(WEB), None);
    assert_eq!(code_of(&launchd, bootout_args(&label(WEB))), Some(3));
}

#[test]
fn preload_holds_a_job_not_running_with_no_runs() {
    let launchd = FakeLaunchd::new();
    launchd.preload(WEB, &plist(WEB), false);
    let job = launchd.job(WEB).expect("the job");
    assert_eq!((job.running, job.runs), (false, 0));
}

#[test]
fn a_command_the_fake_does_not_know_cannot_start() {
    let launchd = FakeLaunchd::new();
    let err = launchd.run(&args(&["reboot"])).expect_err("unknown");
    assert!(matches!(err, LaunchctlError::Spawn { .. }));
}

#[test]
fn a_run_that_crashes_after_its_nth_running_print_stays_loaded_and_not_running() {
    let launchd = FakeLaunchd::new();
    launchd.then_ends(WEB, 2, Ending::Crash);
    launchd.run(&bootstrap_args(&plist(WEB))).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    let JobStatus::Loaded(info) = status(&launchd, WEB) else {
        panic!("the job stays loaded");
    };
    assert_eq!(info.state, JobState::NotRunning);
    assert_eq!(info.pid, None);
    assert_eq!(info.last_exit_status, Some(1));
    assert_eq!(info.runs, Some(1));
}

#[test]
fn a_run_that_is_unloaded_after_its_first_running_print_is_gone_afterwards() {
    let launchd = FakeLaunchd::new();
    launchd.then_ends(WEB, 1, Ending::Unload);
    launchd.run(&bootstrap_args(&plist(WEB))).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), None);
    assert_eq!(launchd.job(WEB), None);
}

#[test]
fn a_fate_of_no_prints_ends_the_run_as_it_starts() {
    let launchd = FakeLaunchd::new();
    launchd.then_ends(WEB, 0, Ending::Crash);
    launchd.then_ends(DB, 0, Ending::Unload);
    for name in [WEB, DB] {
        assert_eq!(code_of(&launchd, bootstrap_args(&plist(name))), Some(0));
    }
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    assert_eq!(state(&launchd, DB), None);
}

#[test]
fn queued_fates_are_given_one_per_start_then_the_steady_one_then_none() {
    let launchd = FakeLaunchd::new();
    launchd.then_ends(WEB, 1, Ending::Crash);
    launchd.always_ends(WEB, 2, Ending::Crash);
    launchd.preload(WEB, &plist(WEB), false);
    let kick = kickstart_args(&label(WEB));
    // First start: the queued fate, one print.
    launchd.run(&kick).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    // Second start: the steady fate, two prints.
    launchd.run(&kick).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    // Another label has no fate and lives.
    launchd.run(&bootstrap_args(&plist(DB))).expect("an exit");
    for _ in 0..5 {
        assert_eq!(state(&launchd, DB), Some(JobState::Running));
    }
}

#[test]
fn prints_of_a_job_that_is_not_running_do_not_count_toward_its_fate() {
    let launchd = FakeLaunchd::new();
    launchd.idle_on_load(WEB);
    launchd.then_ends(WEB, 1, Ending::Crash);
    launchd.run(&bootstrap_args(&plist(WEB))).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    launchd.run(&kickstart_args(&label(WEB))).expect("an exit");
    assert_eq!(state(&launchd, WEB), Some(JobState::Running));
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
}

#[test]
fn crash_and_unload_end_a_job_on_demand() {
    let launchd = FakeLaunchd::new();
    launchd.preload(WEB, &plist(WEB), true);
    launchd.preload(DB, &plist(DB), true);
    launchd.crash(WEB);
    assert_eq!(state(&launchd, WEB), Some(JobState::NotRunning));
    launchd.unload(DB);
    assert_eq!(state(&launchd, DB), None);
    // Neither touches a job that is not loaded.
    launchd.crash(DB);
    launchd.unload(DB);
    assert_eq!(launchd.job(DB), None);
}

#[test]
fn calls_are_recorded_in_order_whatever_their_answer() {
    let launchd = FakeLaunchd::new();
    let commands = [
        print_args(&label(WEB)),
        bootstrap_args(&plist(WEB)),
        kickstart_args(&label(WEB)),
        bootout_args(&label(WEB)),
        args(&["reboot"]),
    ];
    for command in &commands {
        let _ = launchd.run(command);
    }
    assert_eq!(launchd.calls(), commands.to_vec());
}

#[test]
fn a_clone_shares_the_launchd() {
    let launchd = FakeLaunchd::new();
    let other = launchd.clone();
    other.preload(WEB, &plist(WEB), true);
    assert!(launchd.job(WEB).is_some());
}

/// The clock of the unit control's wait for an unload: the fake launchd unloads a job at its
/// bootout, so a stop finds it unloaded at its first print and never sleeps.
struct NeverSleeps;

impl Clock for NeverSleeps {
    fn mono_secs(&self) -> u64 {
        0
    }

    fn boot_id(&self) -> Result<BootId, BootIdError> {
        BootId::new("the test clock", "boot-1")
    }

    fn sleep_secs(&self, secs: u64) {
        panic!("a stop waited {secs} s for a job the fake launchd unloaded at its bootout");
    }
}

/// A scratch unit directory, and the real unit control over a fake launchd that holds no job.
struct Rig {
    _root: Scratch,
    launchd: FakeLaunchd,
    control: LaunchdUnitControl<FakeLaunchd>,
    units: PathBuf,
}

fn rig() -> Rig {
    let root = Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), "fake-launchd")
        .expect("a scratch directory");
    let units = root.path().join("units");
    std::fs::create_dir(&units).expect("a directory");
    let launchd = FakeLaunchd::new();
    let unload = UnloadWait {
        clock: Arc::new(NeverSleeps),
        bound_secs: 300,
    };
    let control = LaunchdUnitControl::new(launchd.clone(), &units, unload).expect("a control");
    Rig {
        _root: root,
        launchd,
        control,
        units,
    }
}

impl Rig {
    fn plist(&self, name: &str) -> PathBuf {
        self.units.join(format!("{name}.plist"))
    }
}

#[test]
fn start_of_a_job_that_is_not_loaded_bootstraps_it_and_it_is_active() {
    let rig = rig();
    assert!(!rig.control.is_active(WEB).expect("a read"));
    rig.control.start_unit(WEB).expect("a start");
    assert!(rig.control.is_active(WEB).expect("a read"));
    assert_eq!(rig.launchd.job(WEB).expect("the job").plist, rig.plist(WEB));
}

#[test]
fn stop_then_start_boots_the_job_out_then_in_and_leaves_it_running() {
    let rig = rig();
    rig.launchd.preload(WEB, &rig.plist(WEB), true);
    rig.control.stop_unit(WEB).expect("a stop");
    assert!(!rig.control.is_active(WEB).expect("a read"));
    assert_eq!(rig.launchd.job(WEB), None);
    rig.control.start_unit(WEB).expect("a start");
    assert!(rig.control.is_active(WEB).expect("a read"));
    let commands: Vec<String> = rig
        .launchd
        .calls()
        .iter()
        .filter(|call| call[0] == "bootout" || call[0] == "bootstrap")
        .map(|call| call[0].clone())
        .collect();
    assert_eq!(commands, ["bootout", "bootstrap"]);
    assert_eq!(rig.launchd.job(WEB).expect("the job").runs, 1);
}

#[test]
fn start_of_a_loaded_job_that_is_not_running_kickstarts_it() {
    let rig = rig();
    rig.launchd.preload(WEB, &rig.plist(WEB), false);
    rig.control.start_unit(WEB).expect("a start");
    assert!(rig.control.is_active(WEB).expect("a read"));
    let calls = rig.launchd.calls();
    assert!(calls.contains(&kickstart_args(&label(WEB))));
    assert!(!calls.iter().any(|call| call[0] == "bootstrap"));
}

#[test]
fn start_of_a_running_job_does_nothing() {
    let rig = rig();
    rig.launchd.preload(WEB, &rig.plist(WEB), true);
    rig.control.start_unit(WEB).expect("a start");
    assert_eq!(rig.launchd.job(WEB).expect("the job").runs, 1);
    assert!(rig.launchd.calls().iter().all(|call| call[0] == "print"));
}

#[test]
fn is_active_follows_the_job_through_a_crash_and_an_unload() {
    let rig = rig();
    rig.launchd.preload(WEB, &rig.plist(WEB), true);
    assert!(rig.control.is_active(WEB).expect("a read"));
    rig.launchd.crash(WEB);
    assert!(!rig.control.is_active(WEB).expect("a read"));
    rig.control.start_unit(WEB).expect("a start");
    assert!(rig.control.is_active(WEB).expect("a read"));
    rig.launchd.unload(WEB);
    assert!(!rig.control.is_active(WEB).expect("a read"));
}

#[test]
fn a_job_that_ends_after_its_first_running_print_is_seen_active_once_then_started_again() {
    let rig = rig();
    rig.launchd.then_ends(WEB, 1, Ending::Crash);
    rig.control.start_unit(WEB).expect("a start");
    assert!(rig.control.is_active(WEB).expect("a read"));
    assert!(!rig.control.is_active(WEB).expect("a read"));
    rig.control.start_unit(WEB).expect("a start again");
    assert!(rig.control.is_active(WEB).expect("a read"));
    assert_eq!(rig.launchd.job(WEB).expect("the job").runs, 2);
}

#[test]
fn a_bootstrap_that_fails_is_a_failed_start() {
    let rig = rig();
    rig.launchd.fail_bootstrap(WEB);
    let err = rig.control.start_unit(WEB).expect_err("a failed start");
    assert!(err.why.contains("exit 5"), "{err}");
    assert!(!rig.control.is_active(WEB).expect("a read"));
}
