//! A first install whose fetch fails once, end to end in process: the real coordinator's heartbeat
//! with typed orders, the real heartbeat loop over the daemon, and the real executor, over the fake
//! of apt and dpkg, whose repository is unreachable for the first try only. Both clocks are moved
//! by the test: the coordinator's (its deferral backoff) and the loop's (the deferral's retry
//! time).

mod support;
mod support_apt;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use hostkeeper_coordinator::service::Coordinator;
use hostkeeper_daemon::start;
use hostkeeper_hook::Step;
use hostkeeper_link::Verb;
use hostkeeper_link::deferral::DEFERRAL_FILE;
use hostkeeper_observe::ActiveState;
use hostkeeper_proto::hostkeeper::agent::v1 as pb;
use support::Scratch;
use support::coordinated::{HOOK_LINES, Host, convergence_of, coordinator_on, on_host};
use support::typed::set_release;
use support_apt::{AptRig, Health, URI, services};

/// The service of the scenario and the version the coordinator wants.
const SERVICE: &str = "web";
const TARGET: &str = "2.0.0";

/// The coordinator's clock at its start, in seconds.
const COORDINATOR_START: u64 = 1_000;

/// Past the coordinator's default deferral backoff (300 s, more than the 60 s the daemon asks
/// for after a fetch that failed), in seconds.
const PAST_THE_WAIT: u64 = 301;

/// The real coordinator on the state files of `dir`, `web` on the role `daemon`, on the clock
/// `now` (seconds) that the test moves.
fn coordinator(dir: &Path, now: &Arc<AtomicU64>) -> Arc<Coordinator> {
    let now = Arc::clone(now);
    coordinator_on(
        dir,
        SERVICE,
        "",
        Arc::new(move || Duration::from_secs(now.load(Ordering::SeqCst))),
    )
}

/// A host whose daemon started on `apt`, its loop over the in-process link to `coordinator`.
fn host_of(apt: &AptRig, coordinator: &Arc<Coordinator>) -> Host {
    apt.rig
        .manager
        .set("web.service", ActiveState::Active, Some(4242));
    let started =
        start::startup(&apt.rig.settings(), apt.ports(), support::OWN).expect("the daemon starts");
    let daemon = Arc::clone(started.daemon());
    Host::of(daemon, coordinator, Some(started))
}

/// The install of `web` at [`TARGET`] in the answer `n`, and its try.
fn install_try(host: &Host, n: usize) -> u64 {
    let order = host.ordered()[n].clone().expect("an order");
    assert!(
        matches!(&order.verb, Verb::Install(target)
            if target.service.as_str() == SERVICE && target.version.as_str() == TARGET),
        "{order:?}"
    );
    order.order_try
}

/// The lines of the loop's log that say a deferral is not written.
fn not_written(host: &Host) -> Vec<String> {
    host.log
        .lines()
        .into_iter()
        .filter(|line| line.contains("is not written"))
        .collect()
}

/// The scenario's coordinator and host, `web` published at [`TARGET`] and wanted there, the
/// repository unreachable, try 1 of the install run (it ended deferred `fetch_failed`), and the
/// heartbeat that sent its verdict. The coordinator's clock is `now`.
struct Deferred {
    apt: AptRig,
    _dir: Scratch,
    now: Arc<AtomicU64>,
    coordinator: Arc<Coordinator>,
    host: Host,
}

fn deferred(name: &str) -> Deferred {
    let apt = AptRig::new(name);
    for (step, line) in HOOK_LINES {
        apt.rig.launcher.replies(SERVICE, step, &[(0, line)]);
    }
    let dir = Scratch::new(&format!("{name}-coordinator"));
    let now = Arc::new(AtomicU64::new(COORDINATOR_START));
    let coordinator = coordinator(dir.path(), &now);
    let entry = services::publish(&apt, SERVICE, TARGET);
    set_release(&coordinator, SERVICE, TARGET, &entry);
    let mut host = host_of(&apt, &coordinator);
    apt.host.set_health(URI, Health::Unreachable);
    host.beat();
    assert_eq!(install_try(&host, 0), 1);
    assert!(host.dispatch.run_next());
    host.beat();
    assert_eq!(
        host.ordered()[1],
        None,
        "the verdict's heartbeat orders nothing"
    );
    assert!(
        host.log.lines().iter().any(|line| line.contains(
            "try 1 of web, which is not installed, ended deferred: \
                 fetch_failed"
        )),
        "{:?}",
        host.log.lines()
    );
    Deferred {
        apt,
        _dir: dir,
        now,
        coordinator,
        host,
    }
}

/// Catches the deferral of a service that is not installed yet (its first install deferred
/// before the executor made its step-record directory) not written, and said at every
/// heartbeat: after the heartbeat that sends the verdict and two more, the deferral of `web` is
/// in its step-record directory, owner only, with the target and the reason, and nothing was
/// logged as not written.
#[test]
fn the_deferral_of_a_first_install_is_written_beside_the_step_records() {
    let mut s = deferred("deferred-first-install-written");
    s.host.beat();
    s.host.beat();
    let dir = s.apt.rig.state.join(SERVICE);
    let file = dir.join(DEFERRAL_FILE);
    let written: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&file).expect("the deferral is written"))
            .expect("JSON");
    assert_eq!(written["target"], TARGET);
    assert_eq!(written["reason"], "fetch_failed");
    let mode = std::fs::metadata(&dir)
        .expect("the directory")
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o700);
    assert_eq!(not_written(&s.host), Vec::<String>::new());
}

/// Catches a first install that is never tried again once its wait is over, and a verdict of
/// the next try the coordinator never hears: the coordinator orders nothing within its backoff;
/// once the repository answers and both clocks are past the wait, it orders try 2, the executor
/// runs the hook's four steps, the coordinator lists `web` at the target with try 2's verdict,
/// reads it converged and orders nothing more, and the deferral is gone.
#[test]
fn a_first_install_deferred_by_a_failed_fetch_is_installed_by_the_next_try() {
    let mut s = deferred("deferred-first-install-retried");
    s.host.beat();
    assert_eq!(
        s.host.ordered()[2],
        None,
        "the coordinator waits out its backoff"
    );

    s.apt.host.set_health(URI, Health::Up);
    s.now.fetch_add(PAST_THE_WAIT, Ordering::SeqCst);
    s.host.clock.advance(PAST_THE_WAIT);
    s.host.beat();
    assert_eq!(install_try(&s.host, 3), 2);
    assert!(s.host.dispatch.run_next());
    assert_eq!(
        s.apt.rig.launcher.steps(SERVICE),
        [Step::Prepare, Step::Cutover, Step::Verify, Step::Cleanup]
    );

    s.host.beat();
    s.host.beat();
    assert_eq!(s.host.ordered()[4..], [None, None]);
    let listed = on_host(&s.coordinator, SERVICE).expect("web on the host");
    assert_eq!(listed.installed_version.as_deref(), Some(TARGET));
    let last = listed.last_update.expect("a verdict");
    assert_eq!(
        (last.outcome, last.order_try),
        (pb::Outcome::Succeeded as i32, Some(2)),
        "{last:?}"
    );
    assert_eq!(
        convergence_of(&s.coordinator, SERVICE)["state"],
        "converged"
    );
    assert!(!s.apt.rig.state.join(SERVICE).join(DEFERRAL_FILE).exists());
}
