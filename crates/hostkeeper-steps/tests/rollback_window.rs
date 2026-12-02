//! The rollback window: a `rollback` that defers is run again at the hook's wait until it
//! completes or `rollback_defer_secs` has passed since its first deferral, measured on the
//! clock through a restart of the updater and begun again after a boot; and the end of the
//! standard error of the step that decided an update, which the record keeps with its verdict.

mod support;

use std::sync::Arc;

use hostkeeper_hook::{Class, Phase, Step, Verdict};
use hostkeeper_steps::record::CrashGate;
use hostkeeper_steps::{CrashPoint, Finished, Loaded, UpdateOrder};
use support::{DEFER, FAIL, OK, Reply, Rig};

/// A `rollback` that defers and asks for no wait.
const DEFER_NOW: Reply = Reply::Exit(75, Some(r#"{"retry_after_secs":0}"#));

fn fin(verdict: Verdict) -> Finished {
    Finished {
        verdict,
        reason: None,
    }
}

/// The rig's order, its rollback window `secs` long.
fn window(rig: &Rig, secs: u64) -> UpdateOrder {
    let mut order = rig.order();
    order.bounds.rollback_defer_secs = secs;
    order
}

/// How often `rollback` ran.
fn rollbacks(rig: &Rig) -> usize {
    let steps = rig.fake.steps();
    steps.iter().filter(|step| **step == Step::Rollback).count()
}

/// Catches a deferred `rollback` given up after a count of runs while its window is open, the
/// defect that halted a host whose old instance still drained: a `prepare` that fails, then a
/// `rollback` that defers five times at 100 s within a window of 600 s and then succeeds, ends
/// as the failure of `prepare`, after five waits of 100 s and six runs of `rollback`.
#[test]
fn a_deferred_rollback_is_run_again_at_its_wait_until_it_completes() {
    let rig = Rig::new("window-completes");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake
        .say(Step::Rollback, &[DEFER, DEFER, DEFER, DEFER, DEFER, OK]);
    let finished = rig.runner().run(&window(&rig, 600)).unwrap();
    assert_eq!(
        finished,
        fin(Verdict::Failed {
            phase: Phase::BeforeCommit,
            class: Class::Release,
        })
    );
    assert_eq!(rig.clock.slept(), [100; 5]);
    assert_eq!(rollbacks(&rig), 6);
}

/// Catches a `rollback` deferred for ever, or given up before its window has passed: one that
/// always defers at 100 s in a window of 600 s runs at 0, 100, ... 600 s after its first
/// deferral, seven runs, and the deferral at 600 s, with nothing left of the window, is a halt.
#[test]
fn a_rollback_that_defers_past_its_window_is_a_halt() {
    let rig = Rig::new("window-passes");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER; 20]);
    let finished = rig.runner().run(&window(&rig, 600)).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [100; 6]);
    assert_eq!(rollbacks(&rig), 7);
}

/// Catches a last wait that runs past the window, so that the window is overrun or its end
/// never tried: in a window of 250 s, deferrals at 100 s wait 100, 100, and then the 50 s that
/// are left, and the run at the window's end is the last.
#[test]
fn the_last_wait_is_cut_to_what_is_left_of_the_window() {
    let rig = Rig::new("window-last-wait");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER; 20]);
    let finished = rig.runner().run(&window(&rig, 250)).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [100, 100, 50]);
    assert_eq!(rollbacks(&rig), 4);
}

/// Catches a `rollback` that asks for no wait run again at once for as long as its window
/// lasts: it waits a second between runs, so a window of 3 s holds four runs.
#[test]
fn a_rollback_that_asks_for_no_wait_waits_a_second() {
    let rig = Rig::new("window-no-wait");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER_NOW; 20]);
    let finished = rig.runner().run(&window(&rig, 3)).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [1, 1, 1]);
    assert_eq!(rollbacks(&rig), 4);
}

/// Catches a window that begins again when the updater restarts, so that a host that keeps
/// restarting never gives a `rollback` up: the updater dies in the second run, 100 s after the
/// first deferral, and comes back 450 s later; a window of 600 s then has 50 s left, waited
/// once, and the deferral at its end is a halt.
#[test]
fn the_window_is_kept_through_a_restart_of_the_updater() {
    let rig = Rig::new("window-restart");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER; 20]);
    // The runs: `prepare`, the first `rollback`, then the second, in which the updater dies.
    rig.fake
        .lose_run
        .store(3, std::sync::atomic::Ordering::SeqCst);
    let order = window(&rig, 600);
    assert!(rig.runner().run(&order).is_err());
    rig.clock.advance(450);
    let finished = rig.runner().run(&order).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [100, 50]);
    assert_eq!(rollbacks(&rig), 4);
}

/// Catches the start of the window kept only in memory while the updater waits, so that an
/// updater that dies in every first wait begins the window again each time: the updater dies at
/// its first write after the first wait, and comes back 450 s later; the window of 600 s, begun
/// at the first deferral, then has 50 s left.
#[test]
fn the_window_is_kept_through_an_updater_that_dies_in_its_first_wait() {
    let rig = Rig::new("window-dies-waiting");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER; 20]);
    let clock = Arc::clone(&rig.clock);
    let gate: CrashGate = Arc::new(move |point| {
        matches!(point, CrashPoint::BeforeWrite(_)) && !clock.slept().is_empty()
    });
    let order = window(&rig, 600);
    assert!(rig.runner_gated(gate).run(&order).is_err());
    rig.clock.advance(450);
    let finished = rig.runner().run(&order).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [100, 50]);
    assert_eq!(rollbacks(&rig), 2);
}

/// Catches a window begun before a boot that runs out at once after it, or never: the clock
/// of another boot says nothing of the time that passed, so the window begins again when the
/// updater first looks at it after the boot, and is then as long as it was.
#[test]
fn the_window_begins_again_after_a_boot() {
    let rig = Rig::new("window-boot");
    rig.fake.say(Step::Prepare, &[FAIL]);
    rig.fake.say(Step::Rollback, &[DEFER; 20]);
    rig.fake
        .lose_run
        .store(3, std::sync::atomic::Ordering::SeqCst);
    let order = window(&rig, 250);
    assert!(rig.runner().run(&order).is_err());
    rig.clock.reboot("boot-b");
    rig.clock.advance(1000);
    let finished = rig.runner().run(&order).unwrap();
    assert_eq!(finished, fin(Verdict::Halt));
    assert_eq!(rig.clock.slept(), [100, 100, 100, 50]);
    assert_eq!(rollbacks(&rig), 6);
}

/// What `verify` writes to standard error when it fails.
const VERIFY_SAID: &[&str] = &["GET /readyz: 503", "cache lock held by pid 4242"];
/// What a deferred `rollback` writes there while the old instance drains.
const ROLLBACK_SAID: &[&str] = &["web@b still drains"];

/// The step record's end of the standard error of the step that decided the update.
fn finished_stderr(rig: &Rig) -> Vec<String> {
    let Loaded::Current(record) = rig.store().load().unwrap() else {
        panic!("no record");
    };
    record.finished_stderr().to_vec()
}

/// Catches the standard error of a failed `verify` lost to the `rollback` after it: a `verify`
/// that fails writing two lines, then a `rollback` that defers writing its own and succeeds,
/// ends `Failed` with `verify`'s two lines; the copy kept for the rollback is not left behind.
#[test]
fn a_rollback_that_succeeds_reports_the_standard_error_of_the_failure() {
    let rig = Rig::new("stderr-cause");
    rig.fake
        .say(Step::Verify, &[Reply::Wrote(1, None, VERIFY_SAID)]);
    let draining = Reply::Wrote(75, Some(r#"{"retry_after_secs":10}"#), ROLLBACK_SAID);
    rig.fake.say(Step::Rollback, &[draining, OK]);
    let finished = rig.runner().run(&rig.order()).unwrap();
    assert_eq!(
        finished.verdict,
        Verdict::Failed {
            phase: Phase::GateRelease,
            class: Class::Release,
        }
    );
    assert_eq!(finished_stderr(&rig), VERIFY_SAID);
    let Loaded::Current(record) = rig.store().load().unwrap() else {
        panic!("no record");
    };
    assert_eq!(record.progress.cause_stderr_tail, Vec::<String>::new());
}

/// Catches a halt reported with the standard error of the step before it: a `rollback` that
/// fails is a halt, with its own lines.
#[test]
fn a_rollback_that_fails_reports_its_own_standard_error() {
    let rig = Rig::new("stderr-rollback-fails");
    rig.fake
        .say(Step::Verify, &[Reply::Wrote(1, None, VERIFY_SAID)]);
    rig.fake
        .say(Step::Rollback, &[Reply::Wrote(1, None, ROLLBACK_SAID)]);
    let finished = rig.runner().run(&rig.order()).unwrap();
    assert_eq!(finished.verdict, Verdict::Halt);
    assert_eq!(finished_stderr(&rig), ROLLBACK_SAID);
}

/// Catches the lines of an earlier step given with a failure that wrote none, and lines given
/// with a success: a `verify` that defers writing a line, then fails writing nothing, ends with
/// no lines; an update whose `verify` deferred writing a line and then passed reports none.
#[test]
fn a_failure_that_wrote_nothing_and_a_success_report_no_standard_error() {
    let rig = Rig::new("stderr-none");
    let warming = Reply::Wrote(75, Some(r#"{"retry_after_secs":10}"#), &["warming up"]);
    rig.fake.say(Step::Verify, &[warming.clone(), FAIL]);
    rig.runner().run(&rig.order()).unwrap();
    assert_eq!(finished_stderr(&rig), Vec::<String>::new());

    let rig = Rig::new("stderr-success");
    rig.fake.say(Step::Verify, &[warming, OK]);
    let finished = rig.runner().run(&rig.order()).unwrap();
    assert_eq!(
        finished.verdict,
        Verdict::Succeeded {
            promotion_pending: false
        }
    );
    assert_eq!(finished_stderr(&rig), Vec::<String>::new());
    let Loaded::Current(record) = rig.store().load().unwrap() else {
        panic!("no record");
    };
    assert_eq!(record.progress.stderr_tail, ["warming up"]);
}
