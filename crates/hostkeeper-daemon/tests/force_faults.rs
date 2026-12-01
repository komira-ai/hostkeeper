//! A force that meets a fault in its own files or in the version it resumes: what it answers, and
//! that it changes nothing of the host before it does. And the reconcile a force runs after its
//! switch (design section 5.6, step 13a): the target's boot step, before its units start, told
//! of the force; how a failure of it ends the force; and a package whose whole effect is its
//! hook, which a force with no boot step cannot apply.

mod support;
mod support_apt;
mod support_host;

use std::fs;
use std::num::NonZeroU64;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use hostkeeper_config::manifest::HostkeeperVersion;
use hostkeeper_daemon::testing::AdditiveFault;
use hostkeeper_daemon::{Daemon, Refusal, Reply};
use hostkeeper_hook::{Class, Params, Phase, Step, Verdict};
use hostkeeper_placed::testing::{Event, UnitCall};
use hostkeeper_steps::{Bound, CrashPoint, Finished, ForceFailure, ForceVerdict, Layout};
use support::force::{UNIT, WEB, failed, link_of, started, succeeded};
use support::{alerting, crash_at, lines, name};
use support_host::{NativeHost, runs};

/// A daemon of `rig` whose step records fail to write from the `nth` write on.
fn failing_from(rig: &NativeHost, nth: u64) -> Daemon {
    let seam = crash_at(
        Some(CrashPoint::BeforeWrite(nth)),
        Arc::new(AtomicU64::new(0)),
    );
    rig.daemon().with_stores(seam)
}

/// `web` at 1.0.0 whose update of 1.0.0 lost its `prepare` (the launcher lost the step, so the
/// record holds it running), with 3.0.0 beside it.
fn lost_update(label: &str) -> NativeHost {
    let rig = NativeHost::new(label);
    rig.add(WEB, "1.0.0");
    rig.pin(WEB, "3.0.0");
    let (daemon, _) = rig.booted();
    rig.launcher.lose(WEB, Step::Prepare);
    let lost = daemon.order(&rig.update(WEB, "1.0.0", 1));
    assert_eq!(
        lost.refusal(),
        Some(Refusal::LauncherFailed),
        "{label}: {lost:?}"
    );
    rig
}

/// A force over an update that was lost mid-step writes its records twice before it switches: it
/// flags the update, then closes it `forced_over`. When either write fails the force is refused
/// `store_failed` and `current` is not moved.
#[test]
fn a_force_over_a_lost_update_that_cannot_write_its_records_is_refused() {
    for nth in [1, 2] {
        let rig = lost_update(&format!("force-faults-write-{nth}"));
        let reply = failing_from(&rig, nth).order(&rig.force(WEB, "3.0.0", 2, 0));
        assert_eq!(
            reply.refusal(),
            Some(Refusal::StoreFailed),
            "write {nth}: {reply:?}"
        );
        assert_eq!(
            link_of(&rig, WEB, "current").as_deref(),
            Some("0.0.0"),
            "write {nth}"
        );
    }
}

/// A force that lifts a standing halt clears the halt record: when that write fails the force is
/// refused `store_failed` and `current` is not moved.
#[test]
fn a_force_whose_halt_lift_cannot_clear_the_halt_record_is_refused() {
    let rig = NativeHost::new("force-faults-halt");
    rig.add(WEB, "1.0.0");
    rig.pin(WEB, "3.0.0");
    rig.launcher.exits(WEB, Step::Prepare, &[76]);
    let (daemon, _) = rig.booted();
    let halted = daemon.order(&rig.update(WEB, "1.0.0", 1));
    assert!(
        matches!(
            halted,
            Reply::Finished {
                verdict: Verdict::Halt,
                ..
            }
        ),
        "{halted:?}"
    );
    daemon
        .ctx()
        .halts
        .raise(&name(WEB), 2)
        .expect("hold the service at 2");
    let reply = failing_from(&rig, 1).order(&rig.force(WEB, "3.0.0", 2, 3));
    assert_eq!(reply.refusal(), Some(Refusal::StoreFailed), "{reply:?}");
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("0.0.0"));
}

/// The unfinished force of web to 2.0.0 that a crash after the first write of its record leaves,
/// with 1.0.0 forced before it.
fn crashed_force(label: &str) -> NativeHost {
    let rig = NativeHost::new(label);
    rig.manifest(WEB, "1.0.0", &support_host::runs(WEB, "1.0.0", &[UNIT]));
    rig.manifest(WEB, "2.0.0", &support_host::runs(WEB, "2.0.0", &[UNIT]));
    rig.forced(&rig.daemon(), "1.0.0", 1);
    let seam = crash_at(Some(CrashPoint::AfterWrite(1)), Arc::new(AtomicU64::new(0)));
    let first = rig
        .daemon()
        .with_stores(seam)
        .order(&rig.force(WEB, "2.0.0", 2, 0));
    assert_eq!(first.refusal(), Some(Refusal::StoreFailed), "{first:?}");
    rig
}

fn release_unreadable() -> Finished {
    let Reply::Finished {
        verdict, reason, ..
    } = failed(
        Phase::BeforeCommit,
        Class::Environment,
        "release_unreadable",
    )
    else {
        unreachable!("failed() answers a finished reply")
    };
    Finished { verdict, reason }
}

/// The start pass resumes a force from its record alone, with no entry to stage from: when the
/// version it names is no longer whole on the host (its seal is gone) the force ends `Failed`
/// before the commit, `release_unreadable`, and `current` is not moved.
#[test]
fn a_resumed_force_whose_version_is_gone_fails_release_unreadable() {
    let rig = crashed_force("force-faults-gone");
    let seal = Layout::package(&rig.packages.join(WEB)).seal_path("2.0.0");
    fs::remove_file(seal).expect("the seal of 2.0.0");
    let (_, report) = rig.booted();
    assert_eq!(report.services[WEB].verdict(), Some(release_unreadable()));
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("1.0.0"));
}

/// The start pass of a daemon older than the version's `min_hostkeeper` cannot read the
/// manifest of the force it resumes: the force ends `Failed` before the commit, as the
/// environment's fault (`daemon_too_old`), and `current` is not moved.
#[test]
fn a_resumed_force_the_daemon_is_too_old_for_fails_daemon_too_old() {
    let rig = crashed_force("force-faults-old");
    let old = HostkeeperVersion {
        major: 0,
        minor: 0,
        patch: 9,
    };
    let daemon = Daemon::new(support::config(), rig.dirs(), rig.ports(), old);
    let report = daemon.boot_pass().expect("the start pass");
    assert_eq!(
        report.services[WEB].verdict(),
        Some(Finished {
            verdict: Verdict::Failed {
                phase: Phase::BeforeCommit,
                class: Class::Environment,
            },
            reason: Some("daemon_too_old".to_owned()),
        })
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("1.0.0"));
}

/// The manifest of `web` at `version`, running `run`, whose hook names the boot step `restore`.
fn restoring(version: &str, run: &[&str]) -> String {
    runs(WEB, version, run).replace("[hook]\n", "[hook]\nboot = \"restore\"\n")
}

/// `web` forced to 1.0.0, which runs [`UNIT`] and names no boot step, with `version` beside it
/// as `manifest` says; the placed log is cleared.
fn forced_from_one(label: &str, version: &str, manifest: &str) -> (NativeHost, Daemon) {
    let rig = NativeHost::new(label);
    rig.manifest(WEB, "1.0.0", &runs(WEB, "1.0.0", &[UNIT]));
    rig.manifest(WEB, version, manifest);
    let daemon = rig.daemon();
    rig.forced(&daemon, "1.0.0", 1);
    (rig, daemon)
}

/// The unit calls of the rig's log, and the marks the boot step left (`boot ...`), in order.
fn calls_and_boot(rig: &NativeHost) -> Vec<String> {
    rig.placed_log
        .events()
        .into_iter()
        .filter_map(|event| match event {
            Event::Unit(UnitCall::Stop(unit)) => Some(format!("stop {unit}")),
            Event::Unit(UnitCall::Start(unit)) => Some(format!("start {unit}")),
            Event::Unit(UnitCall::DaemonReload) => Some("reload".to_owned()),
            Event::Mark(mark) if mark.starts_with("boot ") => Some(mark),
            _ => None,
        })
        .collect()
}

/// A force to a version whose hook names a boot step runs it once `current` names the target,
/// after `daemon-reload` and before the target's unit starts, with `updater.after_force = true`
/// and the target's version in its params, bounded by the target's `prepare` and `cutover`
/// bounds together (600 + 300 s); its params file is gone after it; the force succeeds.
///
/// Catches a force that leaves what the hook sets up undone until the daemon's next start (the
/// boot step ran only there), runs it from the version left or after the units started, or does
/// not tell the hook a force came.
#[test]
fn a_force_runs_the_targets_boot_step_after_the_switch_and_before_its_units() {
    let (rig, daemon) = forced_from_one("force-reconcile", "2.0.0", &restoring("2.0.0", &[UNIT]));
    let log = rig.placed_log.clone();
    let current = rig.packages.join(WEB).join("current");
    rig.launcher.during_additive(move |call| {
        let at = fs::read_link(&current)
            .map(|target| target.display().to_string())
            .unwrap_or_default();
        log.push(Event::Mark(format!("boot {} current={at}", call.step)));
    });
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(
        calls_and_boot(&rig),
        [
            format!("stop {UNIT}"),
            "reload".to_owned(),
            "boot restore current=2.0.0".to_owned(),
            format!("start {UNIT}"),
        ]
    );
    let ran = rig.launcher.additive_runs();
    assert_eq!(ran.len(), 1, "{ran:?}");
    assert_eq!(
        (ran[0].service.as_str(), ran[0].step.as_str()),
        (WEB, "restore")
    );
    assert_eq!(
        ran[0].bound,
        Bound::Secs(NonZeroU64::new(900).expect("900"))
    );
    let params = Params::parse(&ran[0].params).expect("the params read");
    assert!(params.after_force(), "{}", ran[0].params);
    assert_eq!(params.target_version(), Some("2.0.0"));
    assert!(!rig.state.join(WEB).join("params.toml").exists());
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
}

/// A boot step that exits 1 fails the force after the commit, `boot_step_failed`, blamed on the
/// release, with one `force_failed` alert naming the step's end: `current` is on the target, its
/// unit is not started, the force record keeps `start_failed` (a token every release reads), and
/// a resend is answered from the record with the same reason. Once the step passes, a second
/// force of the version starts the unit.
///
/// Catches a force that reports a host converged, or starts its unit, while the reconcile of
/// what it needs failed.
#[test]
fn a_force_whose_boot_step_fails_starts_nothing_and_fails_boot_step_failed() {
    let (rig, daemon) = forced_from_one(
        "force-reconcile-fails",
        "2.0.0",
        &restoring("2.0.0", &[UNIT]),
    );
    let (daemon, alerts) = alerting(daemon);
    rig.launcher
        .additive_replies(WEB, &[(1, "{\"reason\":\"no_marker\"}")]);
    let boot_failed = failed(Phase::AfterCommit, Class::Release, "boot_step_failed");
    let order = rig.force(WEB, "2.0.0", 2, 0);
    assert_eq!(daemon.order(&order), boot_failed);
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
    assert!(started(&rig).is_empty(), "{:?}", started(&rig));
    assert!(rig.units.active().is_empty());
    let verdict = rig
        .record(WEB)
        .and_then(|rec| rec.force)
        .and_then(|force| force.verdict);
    assert_eq!(
        verdict,
        Some(ForceVerdict::Failed {
            reason: ForceFailure::StartFailed
        })
    );
    assert_eq!(
        lines(&alerts),
        [
            "hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: the boot step ended with code Some(1): {\"reason\":\"no_marker\"}"
        ]
    );
    let Reply::Finished { reason, resent, .. } = daemon.order(&order) else {
        panic!("a resend is answered from the record");
    };
    assert_eq!(
        (reason.as_deref(), resent),
        (Some("boot_step_failed"), true)
    );
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 3, 0)), succeeded());
    assert_eq!(started(&rig), [UNIT]);
}

/// A boot step whose hook does not start fails the force `boot_step_failed`, and the service's
/// lock is free after it; one whose unit the launcher lost and cannot stop fails it the same way,
/// with an `unstoppable_unit` alert, and keeps the service locked for good (stuck), as a boot
/// step at the daemon's start does: a resend of that force is answered from its record, and
/// another force takes the stuck lock over, as it takes over any step's that could not be
/// stopped.
///
/// Catches a force that lets go of the lock while a boot step may still run, or a stuck lock no
/// force can take over.
#[test]
fn a_force_whose_boot_step_cannot_run_or_be_stopped_fails_and_a_stuck_lock_is_taken_over() {
    let (rig, daemon) = forced_from_one(
        "force-reconcile-lost",
        "2.0.0",
        &restoring("2.0.0", &[UNIT]),
    );
    let (daemon, alerts) = alerting(daemon);
    let boot_failed = failed(Phase::AfterCommit, Class::Release, "boot_step_failed");
    rig.launcher.additive_fault(WEB, AdditiveFault::NoStart);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), boot_failed);
    assert_eq!(daemon.ctx().locks.holder(&name(WEB)), None);
    rig.launcher
        .additive_fault(WEB, AdditiveFault::LostUnstoppable);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 3, 0)), boot_failed);
    assert!(started(&rig).is_empty(), "{:?}", started(&rig));
    let held = daemon.ctx().locks.holder(&name(WEB)).expect("held");
    assert!(held.stuck, "{held:?}");
    let alerts = lines(&alerts);
    assert_eq!(alerts.len(), 3, "{alerts:?}");
    assert!(
        alerts[0].starts_with("hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: the hook did not start"),
        "{alerts:?}"
    );
    assert!(
        alerts[1]
            .starts_with("hostkeeper daemon: level=error alert=unstoppable_unit service=web: "),
        "{alerts:?}"
    );
    assert!(alerts[1].ends_with(", so web stays locked"), "{alerts:?}");
    assert!(
        alerts[2].starts_with(
            "hostkeeper daemon: level=error alert=force_failed service=web: boot_step_failed: "
        ),
        "{alerts:?}"
    );
    let Reply::Finished { reason, resent, .. } = daemon.order(&rig.force(WEB, "2.0.0", 3, 0))
    else {
        panic!("a resend is answered from the record");
    };
    assert_eq!(
        (reason.as_deref(), resent),
        (Some("boot_step_failed"), true)
    );
    assert_eq!(daemon.order(&rig.force(WEB, "1.0.0", 4, 0)), succeeded());
    assert_eq!(daemon.ctx().locks.holder(&name(WEB)), None);
    assert_eq!(started(&rig), [UNIT]);
}

/// A package that runs no unit and has a hook makes its whole effect in its hook. Forced to a
/// version with no boot step, nothing of it is applied: the force fails `hook_not_run` after the
/// commit, runs no step and starts nothing, rather than report the host converged. Forced to a
/// version with a boot step, the force runs it and succeeds.
///
/// Catches a force of a configuration package judged `Succeeded` by an empty run set alone,
/// while none of its configuration was written.
#[test]
fn a_force_of_a_hook_only_package_applies_it_by_its_boot_step_or_fails_hook_not_run() {
    let (rig, daemon) = forced_from_one("force-hook-only", "2.0.0", &runs(WEB, "2.0.0", &[]));
    rig.manifest(WEB, "3.0.0", &restoring("3.0.0", &[]));
    assert_eq!(
        daemon.order(&rig.force(WEB, "2.0.0", 2, 0)),
        failed(Phase::AfterCommit, Class::Release, "hook_not_run")
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
    assert!(rig.launcher.additive_runs().is_empty());
    assert!(started(&rig).is_empty(), "{:?}", started(&rig));
    assert_eq!(daemon.order(&rig.force(WEB, "3.0.0", 3, 0)), succeeded());
    let ran = rig.launcher.additive_runs();
    assert_eq!(ran.len(), 1, "{ran:?}");
    assert_eq!(ran[0].step, "restore");
    assert!(
        Params::parse(&ran[0].params)
            .expect("the params read")
            .after_force()
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("3.0.0"));
}

/// After a force has run the target's boot step, the daemon's next start runs it again from
/// `current`, as at every start, without `updater.after_force`: the step is the hook's
/// reconcile, run by both.
///
/// Catches a boot step that a force runs in place of the start's, or a start that tells the hook
/// of a force that is over.
#[test]
fn the_start_after_a_force_runs_the_boot_step_again_without_the_force_key() {
    let (rig, daemon) = forced_from_one(
        "force-reconcile-start",
        "2.0.0",
        &restoring("2.0.0", &[UNIT]),
    );
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    drop(daemon);
    let (daemon, mut report) = rig.booted();
    daemon.after_boot(
        &mut report,
        &*hostkeeper_daemon::testing::FakeNotifier::new(hostkeeper_daemon::testing::Log::default()),
    );
    let ran = rig.launcher.additive_runs();
    assert_eq!(ran.len(), 2, "{ran:?}");
    let at_start = Params::parse(&ran[1].params).expect("the params read");
    assert!(!at_start.after_force(), "{}", ran[1].params);
    assert_eq!(
        ran[1].bound,
        Bound::Secs(NonZeroU64::new(300).expect("300"))
    );
}

/// A target whose `prepare` bound is 0 (the updater's ceiling) gives the boot step a force runs
/// the ceiling, 3600 s, plus its `cutover` bound, 300 s.
///
/// Catches a force that bounds a boot step which may have to fetch what `prepare` would have by
/// the `cutover` bound alone, or by none.
#[test]
fn a_force_bounds_the_boot_step_by_the_prepare_ceiling_when_prepare_is_0() {
    let manifest = restoring("2.0.0", &[UNIT]).replace("prepare = 600", "prepare = 0");
    let (rig, daemon) = forced_from_one("force-reconcile-ceiling", "2.0.0", &manifest);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    let ran = rig.launcher.additive_runs();
    assert_eq!(ran.len(), 1, "{ran:?}");
    assert_eq!(
        ran[0].bound,
        Bound::Secs(NonZeroU64::new(3900).expect("3900"))
    );
}
