//! `restart` from a coordinator's order (docs/design/host-updates.md, section 3.9): each `run`
//! unit of the release a service runs that is up is stopped and then started, under the
//! service's lock, and nothing else of the host changes; the service `hostkeeper`, a service with
//! no release, a halt, an update that has not finished, a lock held and no unit up are refused
//! with their tokens; a unit that will not stop or start is `restart_failed`, naming it.

mod support;
mod support_apt;
mod support_host;

use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use hostkeeper_config::names::Version;
use hostkeeper_daemon::halt::HELD_HALT_FILE;
use hostkeeper_daemon::locks::Package;
use hostkeeper_daemon::verb::{HookedVerb, PackageDigest};
use hostkeeper_daemon::verbs::restart::REASON_RESTARTED;
use hostkeeper_daemon::{Refusal, Reply, Verb};
use hostkeeper_hook::Verdict;
use hostkeeper_placed::testing::{Event, FakeUnitControl, UnitCall};
use hostkeeper_proto::hostkeeper::agent::v1::{Order, Restart, order};
use hostkeeper_steps::record::{PARAMS_FILE, RECORD_FILE};
use support::{Rig, d, name, snapshot};

/// A record of the step runner's committed fixtures of schema 1 (and one of schema 2).
fn fixture(file: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../hostkeeper-steps/tests/fixtures/kbf-v0.0.64")
        .join(file);
    fs::read_to_string(path).expect("the fixture")
}

/// `web`'s state directory, made, with `record` as its step record.
fn with_record(rig: &Rig, record: &[u8]) -> PathBuf {
    let dir = rig.state.join("web");
    fs::create_dir_all(&dir).expect("the service's directory");
    fs::write(dir.join(RECORD_FILE), record).expect("the record");
    dir
}

/// A record of a finished update whose verdict is a halt.
fn halted_record() -> String {
    let finished = fixture("finished.json");
    let halted = finished.replace(
        "\"Succeeded\": {\n        \"promotion_pending\": true\n      }",
        "\"Halt\"",
    );
    assert_ne!(halted, finished, "the fixture has the verdict");
    halted
}

/// The coordinator's `restart` order of `service`, as `Order.restart` carries it.
fn restart(service: &str) -> Order {
    Order {
        order_id: "restart-7".to_owned(),
        r#try: 1,
        verb: Some(order::Verb::Restart(Restart {
            service: service.to_owned(),
        })),
    }
}

/// The answer to an order that restarted the units.
fn restarted() -> Reply {
    Reply::Finished {
        verdict: Verdict::Succeeded {
            promotion_pending: false,
        },
        reason: Some(REASON_RESTARTED.to_owned()),
        resent: false,
    }
}

/// `web` runs 1.0.0 with the three units `web.service`, `web-b.service` and `web-standby.service`,
/// all of them `run` units.
fn running_web(rig: &Rig) {
    rig.add_units(
        "web",
        "1.0.0",
        &["web.service", "web-b.service", "web-standby.service"],
        &["web.service", "web-b.service", "web-standby.service"],
        &[],
    );
    rig.store.link("web", "current", "1.0.0");
}

/// The stops and starts the service manager was asked for, in order.
fn calls(rig: &Rig) -> Vec<UnitCall> {
    rig.placed_log
        .events()
        .into_iter()
        .filter_map(|event| match event {
            Event::Unit(call @ (UnitCall::Stop(_) | UnitCall::Start(_))) => Some(call),
            _ => None,
        })
        .collect()
}

fn stop(unit: &str) -> UnitCall {
    UnitCall::Stop(unit.to_owned())
}

fn start(unit: &str) -> UnitCall {
    UnitCall::Start(unit.to_owned())
}

/// Catches an order that signals, kicks or restarts a unit that is not up: with `web.service` and
/// `web-b.service` up and the standby unit down, the order stops and then starts the first, then
/// the second, in the manifest's order, and never touches the standby unit; its verdict is
/// `succeeded` with the reason `restarted`; the finished step record of the service, its params
/// file and its halt file are byte for byte as they were (the order writes no record, so the next
/// update's try numbering is unchanged); and the service's lock is let go.
#[test]
fn a_restart_stops_then_starts_each_run_unit_that_is_up_and_writes_nothing() {
    let rig = Rig::new("restart-units");
    running_web(&rig);
    let dir = with_record(&rig, fixture("finished.json").as_bytes());
    fs::write(dir.join(PARAMS_FILE), "left = 1\n").expect("a params file");
    rig.units.set_active("web.service");
    rig.units.set_active("web-b.service");
    let daemon = rig.daemon();
    let before = snapshot(&rig.state);

    assert_eq!(daemon.order(&restart("web")), restarted());

    assert_eq!(
        calls(&rig),
        [
            stop("web.service"),
            start("web.service"),
            stop("web-b.service"),
            start("web-b.service"),
        ]
    );
    assert_eq!(
        rig.units.active().into_iter().collect::<Vec<_>>(),
        ["web-b.service", "web.service"]
    );
    assert_eq!(snapshot(&rig.state), before);
    assert_eq!(daemon.ctx().locks.holder(&name("web")), None);
}

/// Catches the verb given to `execute` and the wire's `restart` case given to `order` going
/// different ways: both restart the unit that is up, the service has no step record afterwards,
/// and the verb decodes from the wire to `Verb::Restart` of the service.
#[test]
fn a_restart_order_is_accepted_by_both_of_the_executors_paths() {
    let rig = Rig::new("restart-paths");
    running_web(&rig);
    rig.units.set_active("web.service");
    let daemon = rig.daemon();
    assert_eq!(
        Verb::try_from(&restart("web")),
        Ok(Verb::Restart(name("web")))
    );
    assert_eq!(daemon.order(&restart("web")), restarted());
    assert_eq!(daemon.execute(Verb::Restart(name("web"))), restarted());
    assert_eq!(
        calls(&rig),
        [
            stop("web.service"),
            start("web.service"),
            stop("web.service"),
            start("web.service"),
        ]
    );
    assert!(!rig.state.join("web").exists());
}

/// Catches an order of the daemon's own service restarting it: `hostkeeper` is refused
/// `self_service` before anything is asked of the service manager, even with its unit up.
#[test]
fn a_restart_of_the_own_service_is_refused() {
    let rig = Rig::new("restart-own");
    rig.add_units(
        "hostkeeper",
        "1.0.0",
        &["hostkeeper.service"],
        &["hostkeeper.service"],
        &[],
    );
    rig.store.link("hostkeeper", "current", "1.0.0");
    rig.units.set_active("hostkeeper.service");
    let daemon = rig.daemon();
    assert_eq!(
        daemon.order(&restart("hostkeeper")),
        Reply::refused(
            Refusal::SelfService,
            "hostkeeper runs this daemon: its package manager restarts it"
        )
    );
    assert_eq!(calls(&rig), []);
}

/// Catches a restart of what is not installed, of a release that cannot be read and of units
/// that are all down: a service with no `current` is `not_installed`, one whose `current` names a
/// directory with no manifest is `release_unreadable`, and one with every unit down is
/// `nothing_running`; none asks the service manager to stop or start.
#[test]
fn a_restart_of_a_service_with_no_release_or_no_unit_up_is_refused() {
    let rig = Rig::new("restart-nothing");
    let daemon = rig.daemon();
    assert_eq!(
        daemon.order(&restart("web")),
        Reply::refused(Refusal::NotInstalled, "web is not installed")
    );

    fs::create_dir_all(rig.packages.join("web").join("3.0.0")).expect("a version directory");
    rig.store.link("web", "current", "3.0.0");
    let reply = daemon.order(&restart("web"));
    assert_eq!(
        reply.refusal(),
        Some(Refusal::ReleaseUnreadable),
        "{reply:?}"
    );

    running_web(&rig);
    assert_eq!(
        daemon.order(&restart("web")),
        Reply::refused(Refusal::NothingRunning, "no run unit of web 1.0.0 is up")
    );
    assert_eq!(calls(&rig), []);
}

/// Catches a restart of a service held by a halt, or with an update that has not finished: a
/// held-halt file, a step record that finished in a halt, one that is `running`, one that is
/// `pending` and one that is `done` are each refused (`halted`, `halted`, `busy`, `busy`, `busy`),
/// and the unit that is up is never stopped.
#[test]
fn a_restart_of_a_halted_service_or_one_with_an_update_under_way_is_refused() {
    let rig = Rig::new("restart-held");
    running_web(&rig);
    rig.units.set_active("web.service");
    let daemon = rig.daemon();
    let halted = |why: &str| Reply::refused(Refusal::Halted, why);
    let held = "web is held by a halt until `clear_halt`";

    let dir = rig.state.join("web");
    fs::create_dir_all(&dir).expect("the service's directory");
    fs::write(dir.join(HELD_HALT_FILE), "3\n").expect("a held halt");
    assert_eq!(daemon.order(&restart("web")), halted(held));
    fs::write(dir.join(HELD_HALT_FILE), "three").expect("a held halt that does not read");
    let reply = daemon.order(&restart("web"));
    assert_eq!(reply.refusal(), Some(Refusal::HaltUnreadable), "{reply:?}");
    fs::remove_file(dir.join(HELD_HALT_FILE)).expect("the halt lifted");

    with_record(&rig, halted_record().as_bytes());
    assert_eq!(daemon.order(&restart("web")), halted(held));
    for (file, target) in [
        ("running.json", "2.0.0"),
        ("pending.json", "2.0.0"),
        ("done.json", "1.4.2"),
    ] {
        with_record(&rig, fixture(file).as_bytes());
        assert_eq!(
            daemon.order(&restart("web")),
            Reply::refused(
                Refusal::Busy,
                format!("the step record of web holds an unfinished order to {target}")
            ),
            "{file}"
        );
    }
    assert_eq!(calls(&rig), []);
}

/// Catches a record that cannot be judged taken for a finished one: a corrupt record is
/// `record_unreadable`, one of a newer schema `record_newer` and a directory in the record's place
/// `store_failed`, and the unit that is up is never stopped.
#[test]
fn a_restart_is_refused_while_the_step_record_cannot_be_read() {
    let rig = Rig::new("restart-record");
    running_web(&rig);
    rig.units.set_active("web.service");
    let daemon = rig.daemon();
    with_record(&rig, b"{");
    let reply = daemon.order(&restart("web"));
    assert_eq!(
        reply.refusal(),
        Some(Refusal::RecordUnreadable),
        "{reply:?}"
    );
    with_record(&rig, fixture("newer-schema.json").as_bytes());
    assert_eq!(
        daemon.order(&restart("web")),
        Reply::refused(
            Refusal::RecordNewer,
            "the step record of web has schema 2, newer than this daemon"
        )
    );
    let dir = rig.state.join("web");
    fs::remove_file(dir.join(RECORD_FILE)).expect("the record removed");
    fs::create_dir(dir.join(RECORD_FILE)).expect("a directory in the record's place");
    let reply = daemon.order(&restart("web"));
    assert_eq!(reply.refusal(), Some(Refusal::StoreFailed), "{reply:?}");
    assert_eq!(calls(&rig), []);
}

/// The update of `service` to 2.0.0, the lock an order of it holds.
fn update_lock() -> Package {
    Package {
        verb: HookedVerb::Update,
        version: Version::new("2.0.0").expect("a version"),
        digest: PackageDigest::new(&d()).expect("a digest"),
    }
}

/// Catches an order that waits for the service's lock or takes no notice of it: with an update's
/// lock held the order is `busy` at once, naming the holder, and nothing is asked of the service
/// manager; once the lock is let go the same order restarts the unit.
#[test]
fn a_restart_is_refused_while_the_service_lock_is_held() {
    let rig = Rig::new("restart-busy");
    running_web(&rig);
    rig.units.set_active("web.service");
    let daemon = rig.daemon();
    let guard = daemon
        .ctx()
        .locks
        .take(&name("web"), update_lock())
        .expect("free");
    assert_eq!(
        daemon.order(&restart("web")),
        Reply::refused(
            Refusal::Busy,
            "web is locked by an order to update it to 2.0.0"
        )
    );
    assert_eq!(calls(&rig), []);
    drop(guard);
    assert_eq!(daemon.order(&restart("web")), restarted());
}

/// Catches a failed start reported as a restart, or one that goes on to the next unit: with the
/// start of `web-b.service` failing, the order is `restart_failed`, its detail names the unit and
/// that it did not start, the first unit is restarted, and the unit after it is not touched; the
/// lock is let go.
#[test]
fn a_unit_that_will_not_start_fails_the_restart_naming_it() {
    let rig = Rig::new("restart-start-fails");
    running_web(&rig);
    for unit in ["web.service", "web-b.service", "web-standby.service"] {
        rig.units.set_active(unit);
    }
    rig.units.fail_start("web-b.service");
    let daemon = rig.daemon();
    let reply = daemon.order(&restart("web"));
    assert_eq!(reply.refusal(), Some(Refusal::RestartFailed), "{reply:?}");
    let Reply::Refused { detail, .. } = reply else {
        panic!("a refusal");
    };
    assert!(
        detail.starts_with("web: the unit web-b.service did not start: "),
        "{detail}"
    );
    assert_eq!(
        calls(&rig),
        [
            stop("web.service"),
            start("web.service"),
            stop("web-b.service"),
            start("web-b.service"),
        ]
    );
    assert_eq!(daemon.ctx().locks.holder(&name("web")), None);
}

/// Catches a failed stop followed by a start: with the stop of `web.service` failing, the order
/// is `restart_failed` naming the unit and that it did not stop, and the unit is not started.
#[test]
fn a_unit_that_will_not_stop_fails_the_restart_and_is_not_started() {
    let rig = Rig::new("restart-stop-fails");
    running_web(&rig);
    rig.units.set_active("web.service");
    rig.units.fail_stop("web.service");
    let daemon = rig.daemon();
    let reply = daemon.order(&restart("web"));
    assert_eq!(reply.refusal(), Some(Refusal::RestartFailed), "{reply:?}");
    let Reply::Refused { detail, .. } = reply else {
        panic!("a refusal");
    };
    assert!(
        detail.starts_with("web: the unit web.service did not stop: "),
        "{detail}"
    );
    assert_eq!(calls(&rig), [stop("web.service")]);
}

/// Catches a service manager that cannot say whether a unit is up taken for one that is down: with
/// every call of the manager failing, the order is `restart_failed` naming the first unit, and
/// nothing is stopped or started.
#[test]
fn a_service_manager_that_cannot_say_what_is_up_fails_the_restart() {
    let rig = Rig::new("restart-asks-fail");
    running_web(&rig);
    let units = Arc::new(FakeUnitControl::failing(rig.placed_log.clone()));
    let daemon = rig.daemon_with(Arc::clone(&rig.placed_fs), units);
    let reply = daemon.order(&restart("web"));
    assert_eq!(reply.refusal(), Some(Refusal::RestartFailed), "{reply:?}");
    let Reply::Refused { detail, .. } = reply else {
        panic!("a refusal");
    };
    assert!(
        detail.starts_with("web: the unit web.service did not answer whether it is up: "),
        "{detail}"
    );
    assert_eq!(calls(&rig), []);
}

/// Catches the lock holder's name drifting: a restart's lock reads `a `restart``.
#[test]
fn the_restart_lock_names_itself() {
    assert_eq!(
        hostkeeper_daemon::locks::Holder::Restart.to_string(),
        "a `restart`"
    );
}

/// Catches a restart's verdict that loses its reason or the unit named in its detail: a
/// refusal `restart_failed` of an order of the loop is reported `failed` with that reason and the
/// unit named in its detail, and a finished `restarted` is `succeeded` with that reason.
#[test]
fn a_restarts_verdict_carries_its_reason_and_the_unit_that_failed() {
    let restart = hostkeeper_link::Order {
        id: hostkeeper_link::OrderId::new("restart-1").expect("an order id"),
        order_try: 1,
        verb: hostkeeper_link::Verb::Restart(name("web")),
    };
    let at = Version::new("1.4.0").expect("a version");
    let failed = Reply::refused(
        Refusal::RestartFailed,
        "web: the unit web.service did not start: boom",
    );
    let result = hostkeeper_daemon::link_adapters::order_result(&restart, &at, &failed);
    assert_eq!(result.outcome, hostkeeper_link::Outcome::Failed);
    assert_eq!(
        result.reason.as_ref().map(hostkeeper_link::Reason::as_str),
        Some("restart_failed")
    );
    assert_eq!(
        result.detail.as_deref(),
        Some("web: the unit web.service did not start: boom")
    );
    let done = Reply::Finished {
        verdict: Verdict::Succeeded {
            promotion_pending: false,
        },
        reason: Some("restarted".to_owned()),
        resent: false,
    };
    let result = hostkeeper_daemon::link_adapters::order_result(&restart, &at, &done);
    assert_eq!(result.outcome, hostkeeper_link::Outcome::Succeeded);
    assert_eq!(
        result.reason.as_ref().map(hostkeeper_link::Reason::as_str),
        Some("restarted")
    );
}
