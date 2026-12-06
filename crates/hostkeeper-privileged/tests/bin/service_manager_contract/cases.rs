//! The daemon cases. Each starts from the state of a tierstore host between two rollouts
//! ([`Rig::serving_b`]: the service installed by the daemon, `@b` serving, `@a` idle) and samples
//! both instances' unit states on a thread of its own for as long as the change runs; "up" is any
//! state an instance's process may run in (`active`, `activating`, `deactivating`, `reloading`).

use std::fs;
use std::path::Path;

use hostkeeper_steps::record::State;

use crate::Programs;
use crate::rig::{
    DAEMON_UNIT, Rig, SERVICE, SLOT_STATE, SYSTEMCTL, Sample, Sampler, UNITS, V2, V3, dpkg_version,
    events, never_both_up, property, run_ok, slot_write, slot_wrote, wait_until,
};

/// How many heartbeats a case lets pass while a drain is held, and after a change settles,
/// before it looks again: what a daemon that races the service manager would do, it does in
/// these.
const BEATS_HELD: usize = 5;

/// The one instance up in the last sample, `a` or `b`; fails the case unless exactly one is.
#[track_caller]
fn one_serving(samples: &[Sample], when: &str) -> &'static str {
    let last = samples.last().expect("a sample");
    assert_eq!(last.up(), 1, "{when}: exactly one instance is up: {last:?}");
    if last.a == "active" { "a" } else { "b" }
}

/// The events of the slot service after the first `mark`, the `start <slot>` ones by slot.
fn starts_since(mark: usize) -> Vec<String> {
    events()
        .into_iter()
        .skip(mark)
        .filter_map(|line| {
            let mut words = line.split(' ');
            (words.next() == Some("start")).then(|| words.next().unwrap_or_default().to_owned())
        })
        .collect()
}

/// `hookless-force` (I41): a force of the a/b service to 2.0.0, with `@b` serving and its drain
/// held while the daemon beats on. The force is the update without the hook's steps: it stops the
/// service's `run` units, installs the package, runs the boot step and starts the service.
///
/// Holds when: the force's verdict is a success; at no sample, from the order to past the verdict,
/// were both instances up (an instance started while the other still drains is the race with the
/// service manager); the force started one instance, `@b`, the one that served, and it is the one
/// up at the end; the package is 2.0.0; and the step record is not left half done. The daemon of
/// this commit starts every `run` unit after the boot step, so the case fails on it
/// (komira-ai/hostkeeper#655).
pub fn hookless_force(programs: &Programs) {
    let mut rig = Rig::start(programs, "hookless-force");
    rig.serving_b();
    let mark = events().len();
    slot_write("drain-gate", "hold");
    let sampler = Sampler::start();
    rig.order("force-1", "force", V2);
    wait_until("the force stops @b, whose drain is held", || {
        rig.check_daemon();
        slot_wrote("drain-waiting-b")
    });
    let seen = rig.beats().len();
    rig.beats_past(seen, BEATS_HELD);
    slot_write("drain-gate", "go");
    rig.succeeded("force-1");
    let seen = rig.beats().len();
    rig.beats_past(seen, BEATS_HELD);
    let samples = sampler.stop();

    never_both_up(&samples, "the force to 2.0.0");
    assert_eq!(
        one_serving(&samples, "after the force"),
        "b",
        "@b serves again"
    );
    assert_eq!(
        starts_since(mark),
        vec!["b".to_owned()],
        "the force started @b once and @a never: {:?}",
        events()
    );
    assert_eq!(
        dpkg_version(SERVICE).as_deref(),
        Some(V2),
        "the force installed 2.0.0"
    );
    rig.record_clean("after the force");
}

/// `force-over-half-done` (I43): an update to 2.0.0 left in `prepare` (the hook held there, the
/// daemon stopped), then, from the daemon's next start, a force to 2.0.0 over it, then a normal
/// update to 3.0.0.
///
/// Holds when: the force's verdict is a success and leaves the step record finished; the update
/// that follows succeeds and its record is a finished success at 3.0.0, with 3.0.0 installed; at
/// no sample, from the force's order to past the update's verdict, were both instances up; and
/// exactly one instance is up at the end, the one the hook's `cutover` made the serving one.
pub fn force_over_half_done(programs: &Programs) {
    let mut rig = Rig::start(programs, "force-over-half-done");
    rig.serving_b();
    slot_write("prepare-gate", "hold");
    rig.order("update-1", "update", V2);
    wait_until("the update's prepare holds", || {
        rig.check_daemon();
        slot_wrote("prepare-waiting")
    });
    run_ok(SYSTEMCTL, &["stop", DAEMON_UNIT]);
    let half = rig.record().expect("the update's step record");
    assert!(
        !matches!(half.state, State::Finished { .. }),
        "the update is left half done: {:?}",
        half.state
    );
    rig.no_order();
    slot_write("prepare-gate", "go");

    let sampler = Sampler::start();
    rig.order("force-1", "force", V2);
    run_ok(SYSTEMCTL, &["start", DAEMON_UNIT]);
    rig.succeeded("force-1");
    rig.record_clean("after the force over the half-done update");
    let seen = rig.beats().len();
    rig.beats_past(seen, BEATS_HELD);

    rig.order("update-2", "update", V3);
    rig.succeeded("update-2");
    let seen = rig.beats().len();
    rig.beats_past(seen, BEATS_HELD);
    let samples = sampler.stop();

    never_both_up(
        &samples,
        "the force over the half-done update and the update after it",
    );
    let serving =
        fs::read_to_string(Path::new(SLOT_STATE).join("serving")).expect("the serving slot");
    assert_eq!(
        one_serving(&samples, "after the update to 3.0.0"),
        serving.trim(),
        "the instance up is the one the hook serves from"
    );
    rig.record_succeeded(V3);
    assert_eq!(
        dpkg_version(SERVICE).as_deref(),
        Some(V3),
        "the update installed 3.0.0"
    );
}

/// `restart-keeps-instance` (I53): `systemctl restart` of the daemon with `@b` serving and `@a`
/// idle, the service's entry declaring the boot step `restore`.
///
/// Holds when: the restart started a new daemon (its main pid changed) that has beaten
/// [`BEATS_HELD`] times; at no sample, from before the restart to then, was `@a` up; `@a` was
/// never started; `@b` runs the same process (its main pid is the one before) and `current` names
/// the version it named.
pub fn restart_keeps_instance(programs: &Programs) {
    let mut rig = Rig::start(programs, "restart-keeps-instance");
    rig.serving_b();
    let b_pid = property(UNITS[1], "MainPID");
    let daemon_pid = property(DAEMON_UNIT, "MainPID");
    let current = rig.current();
    assert!(current.is_some(), "the install made `current`");
    let mark = events().len();
    let seen = rig.beats().len();
    let sampler = Sampler::start();
    // The start of a `Type=notify` unit returns once the daemon is ready, past its boot pass.
    run_ok(SYSTEMCTL, &["restart", DAEMON_UNIT]);
    assert_ne!(
        property(DAEMON_UNIT, "MainPID"),
        daemon_pid,
        "the restart started a new daemon"
    );
    rig.beats_past(seen, BEATS_HELD);
    let samples = sampler.stop();

    if let Some((i, sample)) = samples.iter().enumerate().find(|(_, s)| s.a != "inactive") {
        panic!(
            "the restart brought @a up at sample {i}: {sample:?}\n{:?}",
            events()
        );
    }
    assert_eq!(
        starts_since(mark),
        Vec::<String>::new(),
        "no instance was started"
    );
    assert_eq!(
        property(UNITS[1], "MainPID"),
        b_pid,
        "@b runs the same process"
    );
    assert_eq!(rig.current(), current, "`current` is unchanged");
}
