//! An update whose `verify` fails while the instance it replaces still drains, as the heartbeat
//! loop reports it (`OrderResult`, `UpdateResult` of `hostkeeper.agent.v1`): the `rollback` that
//! defers until the drain is over (exit `75`, `retry_after_secs` 10, as tierstore's hook does
//! while both of its instances run) is run again at the hook's wait until it completes, and the
//! host is left on the release it rolled back to, healthy and holding no halt; and the end of
//! the failing step's standard error is in the verdict, so that the coordinator's copy says why
//! `verify` failed.

mod support;
mod support_apt;

use std::ffi::OsString;
use std::fs;
use std::io::{self, Write};
use std::sync::Arc;

use hostkeeper_config::names::Version;
use hostkeeper_daemon::link_adapters::{DaemonHalts, DaemonObserver, DaemonOrders, DaemonRecords};
use hostkeeper_daemon::testing::ScriptedLauncher;
use hostkeeper_daemon::{Daemon, Ports};
use hostkeeper_hook::{Class, Phase, Step};
use hostkeeper_link::{
    Entry, Health, HeldHalts, Liveness, Order, OrderId, OrderResult, OrderSink, Outcome,
    PackageDigest, ServiceObserver, ServiceRecords, Target, Verb,
};
use hostkeeper_observe::ActiveState;
use hostkeeper_steps::{
    AdditiveCall, Captured, Clock, LaunchError, Program, Ring, Spawner, StepCall, StepExit,
    StepLauncher, SystemdLauncher, ToolCall, ToolExit,
};
use serde_json::{Value, json};
use support::versions::entry_of;
use support::{OWN, config, name};
use support_apt::{AptRig, UNIT, services};

/// The release `web` runs before the update.
const BEFORE: &str = "1.0.0";
/// The release the update installs, whose `verify` fails.
const AFTER: &str = "2.0.0";

/// `verify`'s last line: the new release does not serve.
const NOT_READY: &str =
    r#"{"class":"release","reason":"not_ready","detail":"the new instance does not serve"}"#;

/// `rollback`'s last line while the instance it would bring back still drains: tierstore's.
const DRAINING: &str = r#"{"class":"environment","reason":"draining","detail":"web@b and web@a both run, and one of them drains: the rollback waits","retry_after_secs":10}"#;

/// The update of `web` to [`AFTER`], its package published in the rig's repository with the
/// manifest `manifest` (TOML).
fn update_with(apt: &AptRig, manifest: &str) -> Order {
    let pin = apt.publish(services::deb_of("web", &format!("{AFTER}-1")));
    let (mut entry, _) = entry_of("web", AFTER, manifest);
    entry.digest = pin;
    Order {
        id: OrderId::new("update-web-2.0.0").expect("an id"),
        order_try: 1,
        verb: Verb::Update(Target {
            service: name("web"),
            version: version(AFTER),
            digest: PackageDigest::new(&entry.digest).expect("a digest"),
            index_digest: None,
            entry: Some(Entry::new(entry)),
        }),
    }
}

/// The update of `web` to [`AFTER`], with the manifest the apt rig's packages carry.
fn update(apt: &AptRig) -> Order {
    update_with(apt, &services::manifest_text("web", AFTER))
}

fn version(text: &str) -> Version {
    Version::new(text).expect("a version")
}

/// `web` runs [`BEFORE`], installed from the rig's repository, and the service manager runs its
/// unit: the fake service manager knows no unit it is not told of, and the daemon reports an
/// installed service whose units it does not know as stopped.
fn rig(name: &str) -> AptRig {
    let apt = AptRig::new(name);
    services::installed(&apt, "web", BEFORE);
    apt.rig.manager.set(UNIT, ActiveState::Active, Some(4242));
    apt
}

/// The release `current` names.
fn current(apt: &AptRig) -> String {
    let link = apt.rig.packages.join("web").join("current");
    let link = fs::read_link(link).expect("current");
    link.to_string_lossy().into_owned()
}

/// Catches a deferred `rollback` given up after a count of runs: the incident where four runs
/// ten seconds apart ended in a halt of the service, for its whole group, while the instance the
/// rollback waited on still drained. A `verify` that fails, then a `rollback` that defers every
/// ten seconds for four minutes before it completes: the rollback is run again at the hook's
/// wait, 25 runs over 240 seconds of the clock, the order ends `Failed` in the phase
/// `gate_release` with `verify`'s class and reason (no halt), `current` names the release before
/// the update, the service is healthy and reported at it with nothing updating, and no halt is
/// held.
#[test]
fn a_rollback_that_defers_while_the_old_instance_drains_is_run_until_it_completes() {
    let apt = rig("rollback-drain");
    let rig = &apt.rig;
    let order = update(&apt);
    rig.launcher.replies("web", Step::Verify, &[(1, NOT_READY)]);
    let mut rollback = vec![(75, DRAINING); 24];
    rollback.push((0, r#"{"detail":"rolled back: web@b serves 1.0.0"}"#));
    rig.launcher.replies("web", Step::Rollback, &rollback);
    let daemon = Arc::new(apt.daemon());
    let began = rig.clock.mono_secs();

    let result = DaemonOrders::new(Arc::clone(&daemon)).execute(&order, &version(AFTER));

    assert_eq!(
        (result.outcome, result.phase, result.class),
        (
            Outcome::Failed,
            Some(Phase::GateRelease),
            Some(Class::Release)
        ),
        "{result:?}"
    );
    assert_eq!(
        result.reason.as_ref().map(|reason| reason.as_str()),
        Some("not_ready")
    );
    let rollbacks = rig.launcher.steps("web");
    let rollbacks = rollbacks.iter().filter(|step| **step == Step::Rollback);
    assert_eq!(rollbacks.count(), 25);
    assert_eq!(rig.clock.mono_secs() - began, 240);
    assert_eq!(current(&apt), BEFORE);
    assert_eq!(
        DaemonHalts::new(Arc::clone(&daemon)).holding(&name("web")),
        None
    );
    let seen = DaemonObserver::new(Arc::clone(&daemon)).observe(&name("web"));
    assert_eq!(
        (seen.liveness, seen.health),
        (Liveness::Running, Health::Healthy),
        "{seen:?}"
    );
    let listed = DaemonRecords::new(daemon)
        .installed()
        .expect("the services");
    let web = listed.iter().find(|service| service.name == name("web"));
    let web = web.expect("web is listed");
    assert_eq!((&web.version, &web.updating), (&version(BEFORE), &None));
}

/// Catches a window the manifest declares that does not reach the runner, and a rollback that
/// still defers when its window ends left running or settled as if it had completed: with
/// `rollback_defer_secs = 60` in the manifest and a `rollback` that always defers every ten
/// seconds, the rollback runs at 0, 10, ... 60 seconds, seven runs, and the order ends a halt
/// that the host holds.
#[test]
fn a_rollback_that_still_defers_when_the_declared_window_ends_is_a_halt() {
    let apt = rig("rollback-drain-window");
    let rig = &apt.rig;
    let manifest = services::manifest_text("web", AFTER)
        .replace("[hook]\n", "[hook]\nrollback_defer_secs = 60\n");
    let order = update_with(&apt, &manifest);
    rig.launcher.replies("web", Step::Verify, &[(1, NOT_READY)]);
    rig.launcher
        .replies("web", Step::Rollback, &[(75, DRAINING); 30]);
    let daemon = Arc::new(apt.daemon());
    let began = rig.clock.mono_secs();

    let result = DaemonOrders::new(Arc::clone(&daemon)).execute(&order, &version(AFTER));

    assert_eq!(result.phase, Some(Phase::Halt), "{result:?}");
    let rollbacks = rig.launcher.steps("web");
    let rollbacks = rollbacks.iter().filter(|step| **step == Step::Rollback);
    assert_eq!(rollbacks.count(), 7);
    assert_eq!(rig.clock.mono_secs() - began, 60);
    assert!(
        DaemonHalts::new(daemon).holding(&name("web")).is_some(),
        "the host holds the halt"
    );
}

/// The systemd launcher's programs as a test sees them: every run of a step exits `code`,
/// writing `stdout` and `stderr`.
struct Said {
    code: i32,
    stdout: &'static str,
    stderr: Vec<u8>,
}

impl Spawner for Said {
    fn spawn(&self, _program: Program, _args: &[OsString]) -> io::Result<Captured> {
        let (mut stdout, mut stderr) = (Ring::new(), Ring::new());
        stdout.write_all(self.stdout.as_bytes())?;
        stderr.write_all(&self.stderr)?;
        Ok(Captured {
            code: Some(self.code),
            stdout,
            stderr,
        })
    }
}

/// `verify` through the host's systemd launcher over [`Said`], what it captured read as on a
/// host; every other step and tool through the rig's scripted launcher.
struct VerifyThroughSystemd {
    scripted: Arc<ScriptedLauncher>,
    systemd: SystemdLauncher<Said>,
}

impl StepLauncher for VerifyThroughSystemd {
    fn run(&self, call: &StepCall<'_>) -> Result<StepExit, LaunchError> {
        match call.invocation.step {
            Step::Verify => self.systemd.run(call),
            _ => self.scripted.run(call),
        }
    }

    fn stop(&self, unit: &str) -> Result<(), LaunchError> {
        self.scripted.stop(unit)
    }

    fn run_additive(&self, call: &AdditiveCall<'_>) -> Result<StepExit, LaunchError> {
        self.scripted.run_additive(call)
    }

    fn run_tool(&self, call: &ToolCall<'_>) -> Result<ToolExit, LaunchError> {
        self.scripted.run_tool(call)
    }
}

/// The verdict of the update of `web` whose `verify` exits 1, saying [`NOT_READY`] and writing
/// `stderr`, and whose `rollback` succeeds; as JSON, with the wire's names.
fn verdict_of_a_verify_that_wrote(name: &str, stderr: Vec<u8>) -> Value {
    let apt = rig(name);
    let order = update(&apt);
    let said = Said {
        code: 1,
        stdout: "{\"class\":\"release\",\"reason\":\"not_ready\"}\n",
        stderr,
    };
    let ports = Ports {
        launcher: Arc::new(VerifyThroughSystemd {
            scripted: Arc::clone(&apt.rig.launcher),
            systemd: SystemdLauncher::new(said),
        }),
        ..apt.ports()
    };
    let daemon = Daemon::new(config(), apt.rig.dirs(), ports, OWN);
    let result: OrderResult = DaemonOrders::new(Arc::new(daemon)).execute(&order, &version(AFTER));
    assert_eq!(
        (result.outcome, result.phase),
        (Outcome::Failed, Some(Phase::GateRelease)),
        "{result:?}"
    );
    result.to_json()
}

/// Catches a `verify` that failed reported with nothing of why but its reason token: the
/// heartbeat carries the end of the hook's standard error, line by line, as `log_tail`, so that
/// `hk releases status` shows it with no access to the host's journal; the `rollback` that ran
/// after it, and succeeded, does not take its place.
#[test]
fn a_verify_that_fails_reports_the_end_of_its_standard_error() {
    let stderr = b"GET http://127.0.0.1:9300/readyz: 503 Service Unavailable\r\n\
                   \n\
                   cache lock /var/lib/web/cache.lock held by pid 4242\n"
        .to_vec();
    let verdict = verdict_of_a_verify_that_wrote("rollback-stderr", stderr);
    assert_eq!(
        verdict["log_tail"],
        json!([
            "GET http://127.0.0.1:9300/readyz: 503 Service Unavailable",
            "cache lock /var/lib/web/cache.lock held by pid 4242",
        ])
    );
}

/// Catches a standard error kept whole, past what a heartbeat can carry: of 200 lines of 16
/// bytes (3200 bytes), the last 2 KiB are kept and of them the last 20 lines; a line longer than
/// 200 bytes is cut to 200, ending in `…`.
#[test]
fn the_end_of_a_long_standard_error_is_kept_within_its_bounds() {
    let lines: String = (0..200).map(|n| format!("stderr line {n:03}\n")).collect();
    let verdict = verdict_of_a_verify_that_wrote("rollback-stderr-long", lines.into_bytes());
    let last: Vec<String> = (180..200).map(|n| format!("stderr line {n:03}")).collect();
    assert_eq!(verdict["log_tail"], json!(last));

    let long = format!("{}\n", "E".repeat(300));
    let verdict = verdict_of_a_verify_that_wrote("rollback-stderr-wide", long.into_bytes());
    assert_eq!(
        verdict["log_tail"],
        json!([format!("{}…", "E".repeat(197))])
    );
}
