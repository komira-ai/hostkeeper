//! The hookless `force` on a host (design section 5.6, the host's half): what it refuses and when,
//! the checks it skips, a running step it stops, the order of its parts, the units it starts and
//! waits for, and how it fails.

mod support;
mod support_apt;
mod support_host;

use std::fs;
use std::sync::{Arc, Mutex};

use hostkeeper_config::names::ServiceName;
use hostkeeper_daemon::checks::{Check, Checks};
use hostkeeper_daemon::locks::Package;
use hostkeeper_daemon::testing::{Log, manifest, spawn};
use hostkeeper_daemon::verb::{DIGEST_RULE, HookedVerb, PackageDigest};
use hostkeeper_daemon::{Daemon, Placement, Ports, Refusal, Reply};
use hostkeeper_hook::{Class, Params, Phase, Step, Verdict};
use hostkeeper_placed::testing::{FakeUnitControl, Log as PlacedLog};
use hostkeeper_proto::hostkeeper::release::v1::Target;
use hostkeeper_steps::record::{PARAMS_FILE, RECORD_FILE};
use hostkeeper_steps::{
    Clock, CrashPoint, Finished, ForceFailure, ForceVerdict, RecordStore, StepCall, StepExit,
};
use support::force::{UNIT, WEB, asked_active, calls, failed, link_of, set, started, token_of};
use support::{OWN, config, d, digest, force, lines, name, roots, snapshot};
use support_apt::with_entry;
use support_host::{NativeHost, runs, succeeded, unit};

/// `version` of `web`, with the manifest every rule accepts, published in the host's repository.
fn web(rig: &NativeHost, version: &str) {
    rig.pin(WEB, version);
}

/// Catches a force of `hostkeeper` itself, one without a digest, or one whose service's halt
/// generation or step record cannot be read reaching the package manager, a lock or the disk:
/// each is refused with its token, and nothing is asked, placed or written.
#[test]
fn force_is_refused_for_hostkeeper_and_without_a_registered_digest() {
    let rig = NativeHost::new("force-refused");
    let daemon = rig.daemon();
    assert_eq!(
        daemon.order(&rig.force("hostkeeper", "2.0.0", 1, 1)),
        Reply::Refused {
            refusal: Refusal::SelfService,
            detail: "hostkeeper updates itself by its own path, never by a force".to_owned(),
        }
    );
    assert_eq!(
        daemon.order(&force(WEB, "2.0.0", "", 1, 1)),
        Reply::Refused {
            refusal: Refusal::InvalidOrder,
            detail: format!("the order's force.package_digest {DIGEST_RULE}"),
        }
    );
    assert!(!rig.state.exists());
    for (service, file, text, refusal) in [
        ("api", "held-halt", "two\n", Refusal::HaltUnreadable),
        ("db", RECORD_FILE, "{", Refusal::RecordUnreadable),
    ] {
        let dir = rig.state.join(service);
        fs::create_dir_all(&dir).expect("the service's directory");
        fs::write(dir.join(file), text).expect("the file");
        let reply = daemon.order(&rig.force(service, "2.0.0", 1, 1));
        assert_eq!(reply.refusal(), Some(refusal), "{reply:?}");
    }
    assert!(rig.tools().is_empty());
    assert!(rig.placed_log.events().is_empty());
    for service in ["hostkeeper", WEB, "api", "db"] {
        assert_eq!(daemon.ctx().locks.holder(&name(service)), None, "{service}");
    }
}

/// Catches a refactor that makes a force skip a check it must make, or make one it must skip:
/// the list skips exactly `busy` and the halt; each other check refuses a force with its token
/// and places nothing; and a force runs past an unfinished hooked update of another package and
/// past a standing halt, both of which refuse an `update`.
#[test]
fn force_skips_only_busy_and_the_standing_halt() {
    for check in Check::ALL {
        let skipped = matches!(check, Check::Busy | Check::Halt);
        assert_eq!(Checks::for_force().skips(check), skipped, "{check:?}");
        assert!(!Checks::hooked().skips(check), "{check:?}");
    }
    assert_eq!(Checks::for_force().skipped(), [Check::Busy, Check::Halt]);
    assert!(Checks::hooked().skipped().is_empty());

    let rig = NativeHost::new("force-checks");
    let daemon = rig.daemon();
    let too_new =
        manifest(WEB, "2.4.0").replace("min_hostkeeper = \"0.1.0\"", "min_hostkeeper = \"0.2.0\"");
    rig.manifest(WEB, "2.4.0", &too_new);
    let elsewhere = Target {
        repository: Some("elsewhere".to_owned()),
        ..rig.entry(WEB, "2.5.0")
    };
    let rows = [
        (force("we b", "2.0.0", &d(), 1, 0), "invalid_order"),
        (force(WEB, "2.0.0", &digest("AB"), 1, 0), "invalid_order"),
        (rig.force(WEB, "2.4.0", 1, 0), "daemon_too_old"),
        (
            with_entry(force(WEB, "2.5.0", &elsewhere.digest, 1, 0), &elsewhere),
            "repository_unknown",
        ),
    ];
    for (order, token) in rows {
        let reply = daemon.order(&order);
        assert_eq!(
            token_of(&reply).as_deref(),
            Some(token),
            "{order:?}: {reply:?}"
        );
    }
    assert!(rig.placed_log.events().is_empty());
    assert!(!rig.state.join(WEB).join(RECORD_FILE).exists());

    // Busy: the unfinished update holds every other update off, and the force stops it.
    let rig = NativeHost::new("force-busy");
    rig.add(WEB, "1.0.0");
    web(&rig, "3.0.0");
    let (daemon, _) = rig.booted();
    rig.launcher.lose(WEB, Step::Prepare);
    let lost = daemon.order(&rig.update(WEB, "1.0.0", 1));
    assert_eq!(lost.refusal(), Some(Refusal::LauncherFailed), "{lost:?}");
    let busy = daemon.order(&rig.update(WEB, "3.0.0", 2));
    assert_eq!(busy.refusal(), Some(Refusal::Busy), "{busy:?}");
    assert_eq!(daemon.order(&rig.force(WEB, "3.0.0", 3, 0)), succeeded());
    assert_eq!(rig.launcher.stops(), ["updater-web-prepare-1"]);

    // The halt: a halted service refuses every update, and the force of the held generation runs.
    let rig = NativeHost::new("force-halted");
    rig.add(WEB, "1.0.0");
    web(&rig, "3.0.0");
    let (daemon, _) = rig.booted();
    rig.launcher.exits(WEB, Step::Prepare, &[76]);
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
    let refused = daemon.order(&rig.update(WEB, "3.0.0", 2));
    assert_eq!(refused.refusal(), Some(Refusal::Halted), "{refused:?}");
    assert_eq!(daemon.order(&rig.force(WEB, "3.0.0", 3, 0)), succeeded());
}

/// Catches a floor of the host's own: with 3.0.0 running, a force to 2.0.0 runs to `Succeeded`,
/// `previous` names 3.0.0, and the downgrade adds no path to the state directory or beside
/// `placed.json`.
#[test]
fn force_to_an_older_version_is_accepted_with_no_local_floor() {
    let rig = NativeHost::new("force-older");
    let daemon = rig.daemon();
    web(&rig, "3.0.0");
    web(&rig, "2.0.0");
    rig.forced(&daemon, "3.0.0", 1);
    let paths = |rig: &NativeHost| -> Vec<std::path::PathBuf> {
        let mut paths: Vec<_> = snapshot(&rig.state)
            .into_iter()
            .map(|(path, _)| path)
            .collect();
        paths.extend(
            snapshot(&rig.scratch.path().join("placed"))
                .into_iter()
                .map(|(path, _)| path),
        );
        paths
    };
    let before = paths(&rig);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
    assert_eq!(link_of(&rig, WEB, "previous").as_deref(), Some("3.0.0"));
    assert_eq!(paths(&rig), before);
}

/// Catches a change to the host before the target is had and checked (design section 8.10,
/// "Force of a version not on the host"): a package whose index entry is not the order's pin
/// (`package_digest_mismatch`) and one from a repository the host does not configure
/// (`repository_unknown`) each fail before the commit with nothing stopped, switched or linked,
/// `current` and the record as they were.
#[test]
fn force_fetches_and_verifies_before_it_stops_anything() {
    let rig = NativeHost::new("force-fetch");
    let daemon = rig.daemon();
    web(&rig, "1.0.0");
    rig.forced(&daemon, "1.0.0", 1);
    let record = fs::read(rig.state.join(WEB).join(RECORD_FILE)).expect("the record");
    let ran = rig.tools().len();
    let other_bytes = Target {
        digest: d(),
        ..rig.entry(WEB, "2.0.0")
    };
    let other_bytes = with_entry(force(WEB, "2.0.0", &d(), 2, 0), &other_bytes);
    let elsewhere = Target {
        repository: Some("elsewhere".to_owned()),
        ..rig.entry(WEB, "2.1.0")
    };
    let elsewhere = with_entry(force(WEB, "2.1.0", &elsewhere.digest, 3, 0), &elsewhere);
    assert_eq!(
        daemon.order(&other_bytes),
        failed(
            Phase::BeforeCommit,
            Class::Release,
            "package_digest_mismatch"
        )
    );
    assert_eq!(
        daemon.order(&elsewhere),
        failed(
            Phase::BeforeCommit,
            Class::Environment,
            "repository_unknown"
        )
    );
    assert!(rig.placed_log.events().is_empty());
    assert!(!rig.tools()[ran..].contains(&"apt-get install".to_owned()));
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("1.0.0"));
    assert_eq!(rig.units.active(), set(&[UNIT]));
    assert_eq!(
        fs::read(rig.state.join(WEB).join(RECORD_FILE)).expect("the record"),
        record
    );
}

/// Catches a halt lifted before the pre-checks, or ignored (design section 5.4): with `web` and
/// `api` halted and held at generation 2, a force with generation 3 that fails its stage leaves
/// the hold at 2 and the halt in place; one that passes clears the halt, removes its held-halt
/// file and runs; and a force of `api` with generation 2 runs and leaves its file at 2.
#[test]
fn force_over_a_standing_halt_lifts_the_halt() {
    let rig = NativeHost::new("force-lift");
    for service in [WEB, "api"] {
        rig.add(service, "1.0.0");
        rig.pin(service, "3.0.0");
        rig.launcher.exits(service, Step::Prepare, &[76]);
    }
    let (daemon, _) = rig.booted();
    let halts = &daemon.ctx().halts;
    for service in [WEB, "api"] {
        let halted = daemon.order(&rig.update(service, "1.0.0", 1));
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
        halts
            .raise(&name(service), 2)
            .expect("hold the service at 2");
    }
    let other_bytes = Target {
        digest: d(),
        ..rig.entry(WEB, "2.0.0")
    };
    let other_bytes = with_entry(force(WEB, "2.0.0", &d(), 2, 3), &other_bytes);
    assert_eq!(
        daemon.order(&other_bytes),
        failed(
            Phase::BeforeCommit,
            Class::Release,
            "package_digest_mismatch"
        )
    );
    assert_eq!(halts.get(&name(WEB)).ok(), Some(2));
    assert!(matches!(
        rig.verdict(WEB),
        Some(Finished {
            verdict: Verdict::Halt,
            ..
        })
    ));
    assert_eq!(daemon.order(&rig.force(WEB, "3.0.0", 3, 3)), succeeded());
    assert_eq!(halts.read(&name(WEB)).ok(), Some(None));
    assert_eq!(daemon.order(&rig.force("api", "3.0.0", 2, 2)), succeeded());
    assert_eq!(halts.get(&name("api")).ok(), Some(2));
}

/// Catches a lift whose write fails being passed over: with `web` halted and its record store
/// failing every write, a force whose generation lifts the halt is refused `store_failed`,
/// nothing is placed or switched, and the halt stands.
#[test]
fn a_halt_lift_that_cannot_be_written_stops_the_force() {
    let rig = NativeHost::new("force-lift-fails");
    rig.add(WEB, "1.0.0");
    rig.pin(WEB, "2.0.0");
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
    drop(daemon);
    let placed_before = rig.placed_log.events().len();
    let failing = rig
        .daemon()
        .with_stores(Arc::new(|_: &ServiceName, store: RecordStore| {
            store.with_crash_gate(Arc::new(|_: CrashPoint| true))
        }));
    let reply = failing.order(&rig.force(WEB, "2.0.0", 2, 1));
    assert_eq!(reply.refusal(), Some(Refusal::StoreFailed), "{reply:?}");
    assert_eq!(rig.placed_log.events().len(), placed_before);
    assert!(matches!(
        rig.verdict(WEB),
        Some(Finished {
            verdict: Verdict::Halt,
            ..
        })
    ));
}

/// Catches a force that stops the wrong unit, waits for the step to end by itself, or closes the
/// update another way (design section 8.10, "Force during a hooked update"): the `cutover` held
/// in the launcher is stopped by the name its record gives, the update ends `Failed`,
/// `forced_over`, with no `rollback` launched and its params file gone, and the force then runs.
#[test]
fn force_stops_a_running_step_and_closes_its_record_forced_over() {
    let rig = NativeHost::new("force-over");
    rig.add(WEB, "1.0.0");
    web(&rig, "2.0.0");
    let (daemon, _) = rig.booted();
    let daemon = Arc::new(daemon);
    let gate = rig.launcher.hold(WEB, Step::Cutover);
    let stops = rig.launcher.stops_seen();
    let updating = {
        let (daemon, order) = (Arc::clone(&daemon), rig.update(WEB, "1.0.0", 1));
        spawn("the update", move || daemon.order(&order))
    };
    gate.entered(&updating).expect("the cutover runs");
    // The force's first wait for the lock is held until the update has ended, so that it stops
    // the step once.
    let waiting = rig.clock.park_next_sleep();
    let forcing = {
        let (daemon, order) = (Arc::clone(&daemon), rig.force(WEB, "2.0.0", 2, 0));
        spawn("the force", move || daemon.order(&order))
    };
    assert_eq!(
        stops.wait(&forcing).expect("the force stops the step"),
        "updater-web-cutover-1"
    );
    waiting
        .entered(&forcing)
        .expect("the force waits for the lock");
    gate.release();
    assert_eq!(
        updating.join().expect("the update"),
        failed(Phase::BeforeCommit, Class::Environment, "forced_over")
    );
    waiting.release();
    assert_eq!(forcing.join().expect("the force"), succeeded());
    assert_eq!(rig.launcher.steps(WEB), [Step::Prepare, Step::Cutover]);
    assert_eq!(rig.launcher.stops(), ["updater-web-cutover-1"]);
    assert!(!rig.state.join(WEB).join(PARAMS_FILE).exists());
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
}

/// Catches a runner that launches `rollback` or `cleanup` for an update a force closed: a
/// `prepare` held in the launcher, with no dead-man, is stopped by the force, and the launcher's
/// log holds that one run and that one stop.
#[test]
fn force_interrupts_a_running_prepare_and_the_runner_launches_no_rollback() {
    let rig = NativeHost::new("force-prepare");
    rig.add(WEB, "1.0.0");
    web(&rig, "2.0.0");
    let (daemon, _) = rig.booted();
    let daemon = Arc::new(daemon);
    let log = Log::default();
    rig.launcher.log_to(log.clone());
    let gate = rig.launcher.hold(WEB, Step::Prepare);
    let stops = rig.launcher.stops_seen();
    let updating = {
        let (daemon, order) = (Arc::clone(&daemon), rig.update(WEB, "1.0.0", 1));
        spawn("the update", move || daemon.order(&order))
    };
    gate.entered(&updating).expect("the prepare runs");
    let waiting = rig.clock.park_next_sleep();
    let forcing = {
        let (daemon, order) = (Arc::clone(&daemon), rig.force(WEB, "2.0.0", 2, 0));
        spawn("the force", move || daemon.order(&order))
    };
    assert_eq!(
        stops.wait(&forcing).expect("the force stops the step"),
        "updater-web-prepare-1"
    );
    waiting
        .entered(&forcing)
        .expect("the force waits for the lock");
    gate.release();
    assert_eq!(
        updating.join().expect("the update"),
        failed(Phase::BeforeCommit, Class::Environment, "forced_over")
    );
    waiting.release();
    assert_eq!(forcing.join().expect("the force"), succeeded());
    assert_eq!(
        lines(&log),
        ["run updater-web-prepare-1", "stop updater-web-prepare-1"]
    );
}

/// Catches a force that touches another service's step, or waits on the step lock: with `api`'s
/// `prepare` holding the step lock, a force of `web` runs to `Succeeded`, `api`'s record keeps
/// its bytes and no unit of `api` is stopped; `api`'s update then ends as it would have.
#[test]
fn force_does_not_wait_for_another_services_step() {
    let rig = NativeHost::new("force-other");
    rig.add("api", "1.0.0");
    web(&rig, "2.0.0");
    let (daemon, _) = rig.booted();
    let daemon = Arc::new(daemon);
    let gate = rig.launcher.hold("api", Step::Prepare);
    let updating = {
        let (daemon, order) = (Arc::clone(&daemon), rig.update("api", "1.0.0", 1));
        spawn("the update", move || daemon.order(&order))
    };
    gate.entered(&updating).expect("api's prepare runs");
    let record = rig.state.join("api").join(RECORD_FILE);
    let before = fs::read(&record).expect("api's record");
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 1, 0)), succeeded());
    assert_eq!(fs::read(&record).expect("api's record"), before);
    assert!(rig.launcher.stops().is_empty());
    gate.release();
    assert_eq!(updating.join().expect("the update"), succeeded());
}

/// Catches a force that lets go of its service's lock before its verdict, or queues what comes
/// meanwhile: while the force waits for its unit (step 15), an update of `web` is `busy` at once,
/// the same force again is `running`, and an update of `api` runs to its end.
#[test]
fn force_takes_the_service_lock_only_and_a_second_order_for_the_service_is_busy_not_queued() {
    let rig = NativeHost::new("force-busy-not-queued");
    web(&rig, "2.0.0");
    rig.add("api", "1.0.0");
    let (daemon, _) = rig.booted();
    let daemon = Arc::new(daemon);
    rig.units.active_after(UNIT, 1);
    let parked = rig.clock.park_next_sleep();
    let forcing = {
        let (daemon, order) = (Arc::clone(&daemon), rig.force(WEB, "2.0.0", 1, 0));
        spawn("the force", move || daemon.order(&order))
    };
    parked
        .entered(&forcing)
        .expect("the force waits for its unit");
    assert_eq!(
        daemon.order(&rig.update(WEB, "2.0.0", 2)),
        Reply::Refused {
            refusal: Refusal::Busy,
            detail: "web is locked by an order to force it to 2.0.0".to_owned(),
        }
    );
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 1, 0)), Reply::Running);
    assert_eq!(daemon.order(&rig.update("api", "1.0.0", 1)), succeeded());
    parked.release();
    assert_eq!(forcing.join().expect("the force"), succeeded());
}

/// Catches a part of a force run out of its order (a start before `daemon-reload`, a stop after
/// the switch): for a target that drops a `run` unit and adds one, the calls are the stop of the
/// `run` units of both versions (the union, in name order), the switch of `current`,
/// `daemon-reload`, and the starts of the target's.
#[test]
fn force_runs_the_steps_in_the_documented_order() {
    let rig = NativeHost::new("force-order");
    let daemon = rig.daemon();
    let (gone, new) = (unit(WEB, "gone"), unit(WEB, "new"));
    rig.manifest(WEB, "1.0.0", &runs(WEB, "1.0.0", &[UNIT, &gone]));
    rig.manifest(WEB, "2.0.0", &runs(WEB, "2.0.0", &[UNIT, &new]));
    rig.forced(&daemon, "1.0.0", 1);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(
        calls(&rig),
        [
            format!("stop {gone}"),
            format!("stop {UNIT}"),
            "switch".to_owned(),
            "reload".to_owned(),
            format!("start {UNIT}"),
            format!("start {new}"),
        ]
    );
}

/// Catches the old manifest's `run` list used for the starts, or every unit of the target
/// started: only the target's `run` unit is started and active; the other unit its package
/// ships is not started.
#[test]
fn force_starts_exactly_the_units_the_target_lists() {
    let rig = NativeHost::new("force-starts");
    let daemon = rig.daemon();
    let (old, extra) = (unit(WEB, "old"), unit(WEB, "extra"));
    rig.manifest(WEB, "1.0.0", &runs(WEB, "1.0.0", &[&old]));
    rig.ship(WEB, "2.0.0", &extra);
    rig.forced(&daemon, "1.0.0", 1);
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(started(&rig), [UNIT]);
    assert_eq!(rig.units.active(), set(&[UNIT]));
    let shipped = rig
        .version_dir(WEB, "2.0.0")
        .join("tree/usr/lib/systemd/system")
        .join(&extra);
    assert!(
        shipped.is_file(),
        "the package ships the unit it does not run"
    );
    assert_eq!(asked_active(&rig, &extra), 0);
}

/// Proves the force's wait is for the run set to be live, as the observer reads it (one unit
/// active, design 5.6): with `force_start_secs` 60 and a first unit that is never active, a second
/// that turns active on its 61st ask passes, on its 62nd fails `start_failed`; either way both
/// units are asked 62 times (one ask before the stop of the version left) and the clock moved 60 seconds, by the force's polls alone; a force
/// that succeeds then watches the unit it saw active for the 15 seconds of `force_settle_secs`
/// (16 looks, 15 more seconds on the clock). The same holds on a clock whose boot id cannot be
/// read: the wait is of this process and ends at its bound, never waits forever nor ends at once.
/// Catches a wait that ends before the bound with no unit active, ends late, or reads another
/// clock.
#[test]
fn force_waits_for_the_run_set_to_be_live_within_force_start_secs() {
    let two = unit(WEB, "two");
    let two = two.as_str();
    let failed_start = failed(Phase::AfterCommit, Class::Release, "start_failed");
    // The settle's looks of the unit that was active: 16 over 15 seconds, only when it succeeds.
    let cases = [(60, succeeded(), 15, 16), (61, failed_start, 0, 0)];
    for (lost, (asks, expected, settled, settle_asks)) in [false, true]
        .into_iter()
        .flat_map(|lost| cases.clone().into_iter().map(move |case| (lost, case)))
    {
        let rig = NativeHost::new("force-wait");
        if lost {
            rig.clock.lose_boot_id();
        }
        let daemon = rig.daemon();
        rig.manifest(WEB, "2.0.0", &runs(WEB, "2.0.0", &[UNIT, two]));
        rig.pin(WEB, "2.0.0");
        rig.units.active_after(UNIT, 1_000);
        rig.units.active_after(two, asks);
        let began = rig.clock.mono_secs();
        assert_eq!(
            daemon.order(&rig.force(WEB, "2.0.0", 1, 0)),
            expected,
            "{asks} {lost}"
        );
        assert_eq!(rig.clock.mono_secs() - began, 60 + settled, "{asks} {lost}");
        // One more ask each, before the stop of the version left: only an active target unit is
        // stopped.
        assert_eq!(asked_active(&rig, UNIT), 62, "{asks} {lost}");
        assert_eq!(asked_active(&rig, two), 62 + settle_asks, "{asks} {lost}");
    }
}

/// Proves a force over a run set with a standby, a unit kept inactive by design (one of
/// tierstore's two instances), reports `Succeeded` as soon as the other unit is active: both
/// units are started, the wait ends on the first ask with no poll (the standby is asked once, at
/// that look, and not again: it was never seen active, so the settle leaves it out), the unit
/// that was active is watched for the 15 seconds of the settle (16 looks), and the record's
/// verdict is `Succeeded`.
/// Catches a force that waits for every unit and fails `start_failed` while the host's heartbeat
/// says Live.
#[test]
fn force_over_a_run_set_with_an_inactive_standby() {
    let rig = NativeHost::new("force-standby");
    let daemon = rig.daemon();
    let standby = unit(WEB, "standby");
    let standby = standby.as_str();
    rig.manifest(WEB, "2.0.0", &runs(WEB, "2.0.0", &[UNIT, standby]));
    rig.pin(WEB, "2.0.0");
    rig.units.active_after(standby, 1_000);
    let began = rig.clock.mono_secs();
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 1, 0)), succeeded());
    assert_eq!(rig.clock.mono_secs() - began, 15);
    assert_eq!(started(&rig), [UNIT, standby]);
    assert_eq!(asked_active(&rig, UNIT), 1 + 1 + 16);
    assert_eq!(
        asked_active(&rig, standby),
        2,
        "asked before the stop and at the look that found the set live, not watched afterwards"
    );
    let record = rig.record(WEB).expect("the record");
    let verdict = record.force.and_then(|force| force.verdict);
    assert_eq!(verdict, Some(ForceVerdict::Succeeded));
}

/// Proves the force stops only the target's units that are running: a first force (no version
/// left) and a force whose target adds a unit the service manager does not know both succeed when
/// the stop of that unit would fail (an OpenRC script not placed yet), and the unit is started.
/// Catches a stop of a target unit that is not active ending the force `link_failed` before
/// anything is installed.
#[test]
fn a_force_does_not_stop_a_target_unit_that_is_not_running() {
    let first = NativeHost::new("force-new-unit-first");
    let two = unit(WEB, "two");
    first.units.fail_stop(&two);
    first.manifest(WEB, "1.0.0", &runs(WEB, "1.0.0", &[&two]));
    first.pin(WEB, "1.0.0");
    assert_eq!(
        first.daemon().order(&first.force(WEB, "1.0.0", 1, 0)),
        succeeded()
    );
    assert_eq!(first.units.active(), set(&[&two]));

    let rig = NativeHost::new("force-new-unit-added");
    let daemon = rig.daemon();
    let three = unit(WEB, "three");
    web(&rig, "1.0.0");
    rig.forced(&daemon, "1.0.0", 1);
    rig.units.fail_stop(&three);
    rig.manifest(WEB, "2.0.0", &runs(WEB, "2.0.0", &[UNIT, &three]));
    rig.pin(WEB, "2.0.0");
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(rig.units.active(), set(&[UNIT, &three]));
}

/// Catches a force that rolls back after a failed start, or fetches the version it left again
/// (design section 8.7): the first force ends `Failed`, `start_failed`, on the target with
/// `previous` the version left and nothing started; a second force to that version downloads
/// nothing and runs to `Succeeded`.
#[test]
fn force_with_unit_that_fails_to_start_reports_failed_and_a_second_force_recovers() {
    let rig = NativeHost::new("force-recovers");
    let daemon = rig.daemon();
    let two = unit(WEB, "two");
    let two = two.as_str();
    web(&rig, "1.0.0");
    rig.manifest(WEB, "2.0.0", &runs(WEB, "2.0.0", &[two]));
    rig.units.fail_start(two);
    rig.forced(&daemon, "1.0.0", 1);
    assert_eq!(
        daemon.order(&rig.force(WEB, "2.0.0", 2, 0)),
        failed(Phase::AfterCommit, Class::Release, "start_failed")
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
    assert_eq!(link_of(&rig, WEB, "previous").as_deref(), Some("1.0.0"));
    assert!(rig.units.active().is_empty());
    let record = rig.record(WEB).expect("the record");
    let verdict = record.force.and_then(|force| force.verdict);
    assert_eq!(
        verdict,
        Some(ForceVerdict::Failed {
            reason: ForceFailure::StartFailed
        })
    );
    assert_eq!(started(&rig), [two]);
    let downloads = rig.downloads();
    assert_eq!(daemon.order(&rig.force(WEB, "1.0.0", 3, 0)), succeeded());
    assert_eq!(rig.downloads(), downloads);
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("1.0.0"));
    assert_eq!(link_of(&rig, WEB, "previous").as_deref(), Some("2.0.0"));
    assert_eq!(rig.units.active(), set(&[UNIT]));
}

/// Catches a failure to reload reported as another reason, rolled back, or followed by a start: a
/// failing `daemon-reload` ends `Failed`, `daemon_reload_failed`, after the commit with `current`
/// on the target and no unit started.
#[test]
fn force_records_daemon_reload_failed_with_the_host_on_the_target() {
    let rig = NativeHost::new("force-reload-fails");
    let daemon = rig.daemon();
    web(&rig, "1.0.0");
    web(&rig, "2.0.0");
    rig.forced(&daemon, "1.0.0", 1);
    rig.units.fail_reload();
    assert_eq!(
        daemon.order(&rig.force(WEB, "2.0.0", 2, 0)),
        failed(
            Phase::AfterCommit,
            Class::Environment,
            "daemon_reload_failed"
        )
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("2.0.0"));
    assert!(started(&rig).is_empty());
    assert_eq!(
        rig.record(WEB)
            .and_then(|record| record.force)
            .and_then(|force| force.verdict),
        Some(ForceVerdict::Failed {
            reason: ForceFailure::DaemonReloadFailed
        })
    );
}

/// Catches a stop of the version left that fails being passed over, or reported after the
/// commit: the service manager refuses every call, and the force ends `Failed`, `link_failed`,
/// before the commit, with `current` where it was.
#[test]
fn a_force_whose_units_cannot_be_stopped_fails_before_the_switch() {
    let rig = NativeHost::new("force-stop-fails");
    web(&rig, "1.0.0");
    web(&rig, "2.0.0");
    rig.forced(&rig.daemon(), "1.0.0", 1);
    let ports = Ports {
        units: Arc::new(FakeUnitControl::failing(PlacedLog::new())),
        ..rig.ports()
    };
    let daemon = Daemon::new(config(), rig.dirs(), ports, OWN);
    assert_eq!(
        daemon.order(&rig.force(WEB, "2.0.0", 2, 0)),
        failed(Phase::BeforeCommit, Class::Environment, "link_failed")
    );
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("1.0.0"));
}

/// Catches a force that cannot stop the running step and goes on, or gives up after one try:
/// the stop is tried twice by name, the force ends `Failed`, `unstopped`, with an alert, and
/// nothing is switched; the step stays flagged.
#[test]
fn a_force_that_cannot_stop_the_running_step_changes_nothing_else() {
    let rig = NativeHost::new("force-unstopped");
    rig.add(WEB, "1.0.0");
    web(&rig, "2.0.0");
    let (daemon, _) = rig.booted();
    let (daemon, alerts) = support::alerting(daemon);
    rig.launcher.lose(WEB, Step::Prepare);
    let lost = daemon.order(&rig.update(WEB, "1.0.0", 1));
    assert_eq!(lost.refusal(), Some(Refusal::LauncherFailed), "{lost:?}");
    rig.launcher.fail_stops(WEB);
    assert_eq!(
        daemon.order(&rig.force(WEB, "2.0.0", 2, 0)),
        failed(Phase::BeforeCommit, Class::Environment, "unstopped")
    );
    assert_eq!(
        rig.launcher.stops(),
        ["updater-web-prepare-1", "updater-web-prepare-1"]
    );
    assert!(
        lines(&alerts)
            .iter()
            .any(|line| line.contains("alert=unstoppable_unit"))
    );
    // Nothing was switched: `current` still names the release `rig.add` installed.
    assert_eq!(
        link_of(&rig, WEB, "current").as_deref(),
        Some(support::BASE)
    );
    assert!(rig.placed_log.events().is_empty());
    assert!(rig.record(WEB).expect("the record").forced);
}

/// Catches a force held off for good by a lock a step that could not be stopped keeps: once it
/// has stopped that step's unit, the force takes the lock over and runs.
#[test]
fn a_force_takes_over_the_lock_of_a_step_that_could_not_be_stopped() {
    let rig = NativeHost::new("force-take-over");
    rig.add(WEB, "1.0.0");
    web(&rig, "2.0.0");
    let (daemon, _) = rig.booted();
    rig.launcher.lose(WEB, Step::Prepare);
    let lost = daemon.order(&rig.update(WEB, "1.0.0", 1));
    assert_eq!(lost.refusal(), Some(Refusal::LauncherFailed), "{lost:?}");
    let held = Package {
        verb: HookedVerb::Update,
        version: hostkeeper_config::names::Version::new("1.0.0").expect("a version"),
        digest: PackageDigest::new(&d()).expect("a digest"),
    };
    daemon
        .ctx()
        .locks
        .take(&name(WEB), held)
        .expect("the lock")
        .keep();
    assert_eq!(daemon.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(rig.launcher.stops(), ["updater-web-prepare-1"]);
    assert_eq!(daemon.ctx().locks.holder(&name(WEB)), None);
}

/// Catches steps 4 to 6 writing a record no hooked update holds, so that a stale flag could close
/// the next update, or touching another service: with `web`'s last update ended, its force
/// writes only its own eight journal entries, and the next update of `web` runs its steps; `api`'s
/// unfinished record keeps its bytes and its unit is not stopped.
#[test]
fn a_force_while_no_hooked_step_runs_sets_no_forced_flag() {
    let rig = NativeHost::new("force-no-flag");
    rig.add(WEB, "1.0.0");
    rig.add("api", "1.0.0");
    web(&rig, "2.0.0");
    web(&rig, "3.0.0");
    let (daemon, _) = rig.booted();
    assert_eq!(daemon.order(&rig.update(WEB, "1.0.0", 1)), succeeded());
    rig.launcher.lose("api", Step::Prepare);
    let lost = daemon.order(&rig.update("api", "1.0.0", 1));
    assert_eq!(lost.refusal(), Some(Refusal::LauncherFailed), "{lost:?}");
    let api = rig.state.join("api").join(RECORD_FILE);
    let before = fs::read(&api).expect("api's record");
    let writes = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let counted = rig
        .daemon()
        .with_stores(support::crash_at(None, Arc::clone(&writes)));
    assert_eq!(counted.order(&rig.force(WEB, "2.0.0", 2, 0)), succeeded());
    assert_eq!(writes.load(std::sync::atomic::Ordering::SeqCst), 8);
    assert!(!rig.record(WEB).expect("web's record").forced);
    assert_eq!(fs::read(&api).expect("api's record"), before);
    assert_eq!(rig.launcher.stops(), Vec::<String>::new());
    let steps = rig.launcher.steps(WEB).len();
    assert_eq!(daemon.order(&rig.update(WEB, "3.0.0", 3)), succeeded());
    assert!(rig.launcher.steps(WEB).len() > steps);
}

/// Catches the placement of the test rig drifting from the daemon's directories: the packages
/// directory the linker reaches is the daemon's own.
#[test]
fn the_rig_links_into_the_daemons_packages_directory() {
    let rig = NativeHost::new("force-rig");
    let placement = Placement {
        roots: roots(),
        fs: rig.placed_fs.clone(),
    };
    assert_eq!(
        placement.fs.host_path(placement.roots.packages().dir()),
        rig.packages
    );
}

/// A hook that keeps the record of the update it is in, as a service's hook does in its own
/// directory, and refuses the params of another update while one is on record (`bad_params`),
/// unless `updater.after_force` says a force ended that one: then its `prepare` sets the record
/// at rest and takes the update its params name. Each run is noted: the step, the target the
/// params name, and whether they carry `updater.after_force`.
#[derive(Default)]
struct KeepingHook {
    record: Mutex<Option<String>>,
    runs: Mutex<Vec<(Step, String, bool)>>,
}

impl KeepingHook {
    fn answer(&self, call: &StepCall<'_>) -> Option<StepExit> {
        let file = call.invocation.params.as_ref().expect("a params file");
        let params = Params::read(file).expect("the params file reads");
        let target = params.target_version().expect("a target").to_owned();
        let step = call.invocation.step;
        self.runs
            .lock()
            .expect("the runs")
            .push((step, target.clone(), params.after_force()));
        let mut record = self.record.lock().expect("the record");
        let held = record.clone().filter(|held| *held != target);
        let code = match (step, held) {
            (Step::Prepare, Some(_)) if params.after_force() => {
                *record = Some(target);
                0
            }
            (_, Some(_)) => 1,
            (Step::Prepare, None) => {
                *record = Some(target);
                0
            }
            (Step::Rollback | Step::Cleanup, None) => {
                *record = None;
                0
            }
            (_, None) => 0,
        };
        let line = (code == 1).then(|| {
            r#"{"class":"environment","reason":"bad_params","detail":"another update is on record"}"#
                .to_owned()
        });
        Some(StepExit {
            code: Some(code),
            last_line: line,
            stderr_tail: Vec::new(),
        })
    }

    /// The runs of the update to `target`: each step, and whether its params carried the key.
    fn runs_of(&self, target: &str) -> Vec<(Step, bool)> {
        let runs = self.runs.lock().expect("the runs");
        runs.iter()
            .filter(|(_, of, _)| of == target)
            .map(|(step, _, told)| (*step, *told))
            .collect()
    }
}

/// Catches a force that leaves the hook's record of the update it stopped as the record of an
/// update still on: a `force_rollback` to 1.0.0 is left in its `verify` (an instance draining),
/// a force to 3.0.0 stops it (`forced_over`), and the hook keeps that rollback on its record. The
/// next update, to 4.0.0, tells the hook on each of its steps that a force came before it, so the
/// hook takes it in place of refusing its params, and it succeeds with no halt; the update after
/// it, to 5.0.0, carries no key.
#[test]
fn the_update_after_a_force_over_a_pending_rollback_succeeds() {
    let rig = NativeHost::new("force-after-rollback");
    rig.add(WEB, "1.0.0");
    for version in ["2.0.0", "4.0.0", "5.0.0"] {
        web(&rig, version);
    }
    let (daemon, _) = rig.booted();
    let daemon = Arc::new(daemon);
    let hook = Arc::new(KeepingHook::default());
    let answers = Arc::clone(&hook);
    rig.launcher
        .answer_steps(Arc::new(move |call: &StepCall<'_>| answers.answer(call)));
    assert_eq!(daemon.order(&rig.update(WEB, "2.0.0", 1)), succeeded());
    assert_eq!(*hook.record.lock().expect("the record"), None);

    let gate = rig.launcher.hold(WEB, Step::Verify);
    let stops = rig.launcher.stops_seen();
    let rolling = {
        let (daemon, order) = (Arc::clone(&daemon), rig.force_rollback(WEB, "1.0.0", 2));
        spawn("the rollback order", move || daemon.order(&order))
    };
    gate.entered(&rolling).expect("the rollback's verify runs");
    let waiting = rig.clock.park_next_sleep();
    let forcing = {
        let (daemon, order) = (Arc::clone(&daemon), rig.force(WEB, "3.0.0", 3, 0));
        spawn("the force", move || daemon.order(&order))
    };
    assert_eq!(
        stops.wait(&forcing).expect("the force stops the verify"),
        "updater-web-verify-2"
    );
    waiting
        .entered(&forcing)
        .expect("the force waits for the lock");
    gate.release();
    assert_eq!(
        rolling.join().expect("the rollback order"),
        failed(Phase::BeforeCommit, Class::Environment, "forced_over")
    );
    waiting.release();
    assert_eq!(forcing.join().expect("the force"), succeeded());
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("3.0.0"));
    assert_eq!(
        hook.record.lock().expect("the record").as_deref(),
        Some("1.0.0")
    );

    assert_eq!(daemon.order(&rig.update(WEB, "4.0.0", 4)), succeeded());
    let steps = [Step::Prepare, Step::Cutover, Step::Verify, Step::Cleanup];
    assert_eq!(hook.runs_of("4.0.0"), steps.map(|step| (step, true)));
    assert_eq!(*hook.record.lock().expect("the record"), None);
    assert_eq!(link_of(&rig, WEB, "current").as_deref(), Some("4.0.0"));

    assert_eq!(daemon.order(&rig.update(WEB, "5.0.0", 5)), succeeded());
    assert_eq!(hook.runs_of("5.0.0"), steps.map(|step| (step, false)));
    assert_eq!(hook.runs_of("2.0.0"), steps.map(|step| (step, false)));
}
