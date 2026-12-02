//! What the daemon's start does around the package manager's host: it removes the `policy-rc.d`
//! file a killed run left, and starts the run units of apt services that no enablement link
//! starts (packages-native.md, the units of a package).

mod support;
mod support_apt;

use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use hostkeeper_daemon::boot::{BootReport, BootStep, Stage};
use hostkeeper_daemon::testing::ScriptedLauncher;
use hostkeeper_daemon::{Ports, start};
use hostkeeper_install::repository::policy;
use hostkeeper_placed::UnitControl;
use hostkeeper_placed::testing::{FakeUnitControl, UnitCall};
use hostkeeper_proto::hostkeeper::release::v1::{Manifest, Target};
use hostkeeper_steps::{
    AdditiveCall, LaunchError, StepCall, StepExit, StepLauncher, ToolCall, ToolExit,
};
use support::{OWN, install};
use support_apt::seen::{install_of, succeeded, unit_calls};
use support_apt::{
    AptRig, Deb, HOOK_PROGRAM, SERVICE, UNIT, hooked_entry, hooked_package, package,
    unlinked_package, with_entry,
};

/// The start of the daemon on `apt`'s rig, as a restart of the daemon.
fn restart(apt: &AptRig) -> hostkeeper_daemon::start::Started {
    start::startup(&apt.rig.settings(), apt.ports(), OWN).expect("the daemon starts")
}

/// Where the rig's host root holds the `policy-rc.d` file.
fn policy_file(apt: &AptRig) -> PathBuf {
    apt.rig.scratch.path().join(policy::POLICY_RC_D)
}

/// Proves a run unit whose unit file has no `[Install]` section is started by hostkeeper at the
/// cutover of its install (the built-in steps), and started again by the start pass of a daemon
/// restart, in the `StartRunUnits` stage before the `boot` steps.
///
/// Catches: a unit nothing starts after a reboot because the package enables nothing.
#[test]
fn a_run_unit_with_no_install_section_is_started_at_cutover_and_at_every_start() {
    let apt = AptRig::new("run-units-unlinked");
    let one = apt.publish(unlinked_package("1.0.0-1"));
    let daemon = apt.daemon();
    assert_eq!(
        daemon.order(&install_of("1.0.0", "1.0.0-1", &one, 1)),
        succeeded()
    );
    assert!(
        unit_calls(&apt).contains(&UnitCall::Start(UNIT.to_owned())),
        "the cutover starts it"
    );
    drop(daemon);

    apt.rig.placed_log.clear();
    let started = restart(&apt);
    assert_eq!(unit_calls(&apt), [UnitCall::Start(UNIT.to_owned())]);
    let stages = &started.boot_report().stages;
    let at = |stage| stages.iter().position(|s| *s == stage).expect("a stage");
    assert!(at(Stage::StartRunUnits) < at(Stage::BootSteps));
}

/// Proves a run unit whose unit file has an `[Install]` target (so the installer links it for
/// systemd) is not started by the start pass.
///
/// Catches: a start pass that restarts what systemd already starts at boot.
#[test]
fn a_run_unit_with_an_install_section_is_left_to_systemd_at_start() {
    let apt = AptRig::new("run-units-linked");
    let one = apt.publish(package("1.0.0-1"));
    let daemon = apt.daemon();
    assert_eq!(
        daemon.order(&install_of("1.0.0", "1.0.0-1", &one, 1)),
        succeeded()
    );
    drop(daemon);

    apt.rig.placed_log.clear();
    let started = restart(&apt);
    assert_eq!(unit_calls(&apt), []);
    assert!(started.boot_report().stages.contains(&Stage::StartRunUnits));
}

/// Proves the start removes a `policy-rc.d` file that is byte-equal to the one hostkeeper writes
/// (a killed run left it), in the `ClearPolicyRcD` stage right after the registration socket, and
/// keeps one an operator wrote.
///
/// Catches: a stale policy file that keeps every service from starting after a package-manager
/// run was killed, or a start that deletes the host's own policy.
#[test]
fn the_start_removes_a_stale_policy_rc_d_of_ours_and_keeps_a_foreign_one() {
    let apt = AptRig::new("run-units-policy");
    let file = policy_file(&apt);
    fs::create_dir_all(file.parent().expect("a directory")).expect("usr/sbin");
    fs::write(&file, policy::TEXT).expect("a stale file");
    let started = restart(&apt);
    assert!(!file.exists(), "the stale file is removed");
    let stages = &started.boot_report().stages;
    assert_eq!(
        stages[..2],
        [Stage::UnlinkRegistrationSocket, Stage::ClearPolicyRcD]
    );
    drop(started);

    fs::write(&file, "#!/bin/sh\nexit 0\n").expect("the operator's file");
    let _ = restart(&apt);
    assert_eq!(
        fs::read_to_string(&file).expect("kept"),
        "#!/bin/sh\nexit 0\n"
    );
}

/// Proves a run unit that cannot be started is an alert naming the service and the unit, and
/// that the start pass still records its stage and goes on.
///
/// Catches: a failed start that stops the daemon's start, or one that no alert reports.
#[test]
fn a_run_unit_that_cannot_be_started_is_an_alert_and_the_start_goes_on() {
    let apt = AptRig::new("run-units-failing");
    let one = apt.publish(unlinked_package("1.0.0-1"));
    let (daemon, log) = support::alerting(apt.daemon());
    assert_eq!(
        daemon.order(&install_of("1.0.0", "1.0.0-1", &one, 1)),
        succeeded()
    );
    apt.rig.units.fail_start(UNIT);
    let mut report = BootReport::default();
    daemon.start_run_units(&mut report);
    assert_eq!(report.stages, [Stage::StartRunUnits]);
    let said = support::lines(&log).join("\n");
    assert!(
        said.contains(&format!("service=web unit={UNIT}: it could not be started")),
        "{said}"
    );
}

/// Proves the start pass starts nothing of a `current` version staged by another installer than
/// `apt`, even when its tree gives a run unit no link.
///
/// Catches: a start pass that starts the units of a `macos-pkg` version (launchd loads them) or
/// of an archive version.
#[test]
fn a_current_version_of_another_installer_is_left_alone() {
    let apt = AptRig::new("run-units-other-installer");
    let dir = apt.rig.packages.join("web").join("1.0.0");
    fs::create_dir_all(dir.join("tree")).expect("the version directory");
    let entry = Target {
        installer: "macos-pkg".to_owned(),
        manifest: Some(Manifest {
            run: vec![UNIT.to_owned()],
            ..Manifest::default()
        }),
        ..Target::default()
    };
    hostkeeper_daemon::target::write(&dir, &entry).expect("target.json");
    std::os::unix::fs::symlink("1.0.0", apt.rig.packages.join("web").join("current"))
        .expect("current");
    let mut report = BootReport::default();
    apt.daemon().start_run_units(&mut report);
    assert_eq!(unit_calls(&apt), []);
}

/// Proves a `policy-rc.d` that cannot be looked at (its directory is a file) is an alert, and
/// that the stage is still recorded and the start goes on.
///
/// Catches: a start that stops at an unreadable policy file, or one whose failure no alert says.
#[test]
fn a_policy_file_that_cannot_be_looked_at_is_an_alert_and_the_start_goes_on() {
    let apt = AptRig::new("run-units-policy-unreadable");
    let file = policy_file(&apt);
    let sbin = file.parent().expect("usr/sbin");
    fs::create_dir_all(sbin.parent().expect("usr")).expect("usr");
    fs::write(sbin, "not a directory").expect("usr/sbin as a file");
    let (daemon, log) = support::alerting(apt.daemon());
    let mut report = BootReport::default();
    daemon.clear_policy_rc_d(&mut report);
    assert_eq!(report.stages, [Stage::ClearPolicyRcD]);
    let said = support::lines(&log).join("\n");
    assert!(
        said.contains("the stale policy-rc.d could not be removed"),
        "{said}"
    );
}

/// The two instances of the hooked service's template, as tierstore runs `tierstore@a` and
/// `tierstore@b`: the hook alternates between them, and only one serves at a time. Template
/// instances are systemd's, so the two tests that use them run on Linux alone.
const INSTANCES: [&str; 2] = ["web@a.service", "web@b.service"];

/// The step the hooked service's manifest names as its `boot` step, as tierstore's names
/// `restore`.
const RESTORE: &str = "restore";

/// The hooked package at `version` whose one unit file is the template `web@.service`, wanted by
/// `multi-user.target`: the tree has no file of either instance's own name.
fn pair_package(version: &str) -> Deb {
    hooked_package(version)
        .without(&format!("usr/lib/systemd/system/{UNIT}"))
        .file(
            "usr/lib/systemd/system/web@.service",
            0o644,
            "[Unit]\nDescription=web %i\n[Service]\nExecStart=/usr/bin/web\n[Install]\nWantedBy=multi-user.target\n",
        )
}

/// The hook command of the hooked package.
fn hook_command() -> [String; 2] {
    [format!("/{HOOK_PROGRAM}"), "update-hook".to_owned()]
}

/// Installs `deb` as version 1.0.0 of the service, whose entry has a hook, runs `run` and names
/// `boot` as its boot step; then leaves no unit active and forgets every call so far.
fn install_hooked_with(apt: &AptRig, deb: Deb, run: &[&str], boot: Option<&str>) {
    let pin = apt.publish(deb);
    let command = hook_command();
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    let mut entry = hooked_entry("1.0.0-1", &pin, &words);
    let manifest = entry.manifest.as_mut().expect("a manifest");
    manifest.run = run.iter().map(|unit| (*unit).to_owned()).collect();
    manifest.hook.as_mut().expect("a hook").boot = boot.map(str::to_owned);
    let order = with_entry(install(SERVICE, "1.0.0", &pin, 1), &entry);
    assert_eq!(apt.daemon().order(&order), succeeded());
    for unit in apt.rig.units.active() {
        apt.rig.units.stop_unit(&unit).expect("a stop");
    }
    apt.rig.placed_log.clear();
}

/// Proves a restart of the daemon starts no unit of a service whose hook names a `boot` step,
/// whichever instance of its template serves: with `web@b` active the start pass leaves `web@a`
/// stopped, and with `web@a` active it leaves `web@b` stopped, so the serving instance is never
/// handed over.
///
/// Catches: a restart of the daemon that starts the idle instance of tierstore's pair, which then
/// takes the listening sockets over from the one that serves, at every restart.
#[cfg_attr(
    not(target_os = "linux"),
    ignore = "a template instance (`web@a.service`) is a systemd unit, not a launchd label: a Mac's daemon refuses the run entry"
)]
#[test]
fn a_restart_starts_no_unit_of_a_hooked_service_beside_the_instance_that_serves() {
    for (serving, idle) in [(INSTANCES[1], INSTANCES[0]), (INSTANCES[0], INSTANCES[1])] {
        let apt = AptRig::new("run-units-hooked-pair");
        install_hooked_with(&apt, pair_package("1.0.0-1"), &INSTANCES, Some(RESTORE));
        apt.rig.units.set_active(serving);

        let started = restart(&apt);

        assert_eq!(unit_calls(&apt), [], "{idle} is left stopped");
        assert_eq!(apt.rig.units.active(), BTreeSet::from([serving.to_owned()]));
        assert!(started.boot_report().stages.contains(&Stage::StartRunUnits));
    }
}

/// A step launcher that answers every step as `inner` does and, at the boot step [`RESTORE`],
/// does what tierstore's `restore` does after a reboot: when neither instance is active, it
/// brings up the one its marker names, `web@b`, and otherwise leaves the units as they are.
struct RestoringLauncher {
    inner: Arc<ScriptedLauncher>,
    units: Arc<FakeUnitControl>,
}

impl StepLauncher for RestoringLauncher {
    fn run(&self, call: &StepCall<'_>) -> Result<StepExit, LaunchError> {
        self.inner.run(call)
    }

    fn stop(&self, unit: &str) -> Result<(), LaunchError> {
        self.inner.stop(unit)
    }

    fn run_additive(&self, call: &AdditiveCall<'_>) -> Result<StepExit, LaunchError> {
        let active = self.units.active();
        if (call.step == RESTORE) & INSTANCES.iter().all(|unit| !active.contains(*unit)) {
            self.units.set_active(INSTANCES[1]);
        }
        self.inner.run_additive(call)
    }

    fn run_tool(&self, call: &ToolCall<'_>) -> Result<ToolExit, LaunchError> {
        self.inner.run_tool(call)
    }
}

/// Proves the start after a reboot, when no instance of the hooked service's template is active,
/// ends with exactly one instance up, the one the hook's `boot` step brings up: the start pass
/// starts neither instance itself, and the boot step runs and succeeds.
///
/// Catches: a start pass that brings both instances up at a boot (the later one takes the
/// sockets over and the earlier one drains), or a fix that leaves the hooked service down after
/// a reboot because its boot step no longer runs.
#[cfg_attr(
    not(target_os = "linux"),
    ignore = "a template instance (`web@a.service`) is a systemd unit, not a launchd label: a Mac's daemon refuses the run entry"
)]
#[test]
fn a_start_after_a_reboot_brings_up_exactly_one_instance_of_a_hooked_service() {
    let apt = AptRig::new("run-units-hooked-reboot");
    install_hooked_with(&apt, pair_package("1.0.0-1"), &INSTANCES, Some(RESTORE));
    let ports = Ports {
        launcher: Arc::new(RestoringLauncher {
            inner: apt.rig.launcher.clone(),
            units: apt.rig.units.clone(),
        }),
        ..apt.ports()
    };

    let started = start::startup(&apt.rig.settings(), ports, OWN).expect("the daemon starts");

    assert_eq!(unit_calls(&apt), [], "the start pass starts no instance");
    assert_eq!(
        apt.rig.units.active(),
        BTreeSet::from([INSTANCES[1].to_owned()])
    );
    let boot = &started.boot_report().services[SERVICE].boot_step;
    assert_eq!(*boot, BootStep::Succeeded);
}

/// Proves a service whose hook names no `boot` step still has its run unit that no link starts
/// started at a restart of the daemon: nothing else would start it after a reboot.
///
/// Catches: a rule that skips every service with a hook command, and so leaves the unlinked unit
/// of a hooked service with no boot step down after a reboot.
#[test]
fn a_hooked_service_with_no_boot_step_still_has_its_unlinked_unit_started() {
    let apt = AptRig::new("run-units-hooked-no-boot");
    let deb = hooked_package("1.0.0-1").file(
        &format!("usr/lib/systemd/system/{UNIT}"),
        0o644,
        "[Unit]\nDescription=web\n[Service]\nExecStart=/usr/bin/web\n",
    );
    install_hooked_with(&apt, deb, &[UNIT], None);

    let _started = restart(&apt);

    assert_eq!(unit_calls(&apt), [UnitCall::Start(UNIT.to_owned())]);
}
