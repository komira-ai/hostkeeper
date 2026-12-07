//! When an operator's force reaches a host, and when it never does.
//!
//! A force (`Releases.Force`) stands in the host group's marks and is sent, at each heartbeat, to
//! each host it ordered until the host settles at the version or reports the force's verdict. A
//! farm Mac once lost its service to a force that had sat pending for hours and was sent at a
//! later heartbeat. These tests hold what the coordinator does today with a force that is not
//! delivered at once:
//!
//! - it is sent only in the reply to a heartbeat that announces `forced-v1`, and is held, not
//!   dropped, while a heartbeat does not: such a host is ordered the update to the forced version
//!   by the update plan instead, with its hook, as a host of a release without the force is;
//! - a host whose daemon did not announce `forced-v1` when the force was called is skipped
//!   (`daemon_too_old`) and is never sent that force;
//! - a new desired version set in the group, or a second force, replaces a force no host has taken
//!   yet, and the first is never sent;
//! - a force of the version a host failed to start is sent to it (komira-ai/hostkeeper#636), and a
//!   host settled at the version is skipped (`already_runs_version`) and sent nothing.
//!
//! Each scenario reads what the coordinator ordered off the heartbeat replies, on every heartbeat
//! while the state holds. No force expires on a clock today, and no heartbeat feature says whether
//! a Mac daemon waits for launchd to unload a job, so neither is tested here
//! (komira-ai/hostkeeper#654).

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::support::{
    Api, Coordinator, Group, Host, LATER, Runs, Said, Spec, said, service_release,
};

/// The host group of the hosts.
const GROUP: &str = "linux";

/// The package forced.
const PACKAGE: &str = "js";

/// The feature a daemon announces to be sent a force.
const FORCED_V1: &str = "forced-v1";

/// How many heartbeats a scenario sends while a state holds, each checked.
const BEATS: usize = 3;

/// What the coordinator says an order is: `verb` of [`PACKAGE`] at `version`.
fn order(verb: &'static str, version: &str) -> Option<Said> {
    Some((verb, PACKAGE.to_owned(), version.to_owned()))
}

/// Whether `said` is a force of [`PACKAGE`] at `version`.
fn is_force_of(said: &Option<Said>, version: &str) -> bool {
    *said == order("force", version)
}

/// The skipped hosts of a force's answer, each as its node id and reason.
fn skipped(response: &proto::ForceResponse) -> Vec<(String, String)> {
    response
        .skipped
        .iter()
        .map(|one| (one.node_id.clone(), one.reason.clone()))
        .collect()
}

/// [`PACKAGE`] at 2.0, whose last update, to 2.0, failed after the commit point: a host on the
/// version it failed to start.
fn failed_at_two() -> Runs {
    Runs::new(PACKAGE, "2.0").failed_update("2.0", agent::FailurePhase::AfterCommit, "start")
}

/// [`PACKAGE`] at 2.0, healthy, its last update to 2.0 a success: a host settled there.
fn settled_at_two() -> Runs {
    Runs::new(PACKAGE, "2.0").updated_to("2.0")
}

/// A coordinator with one group of Linux hosts that lists [`PACKAGE`], two of which may update at
/// once, and no desired version of it yet.
struct Rig {
    coordinator: Coordinator,
    operator: Api,
}

impl Rig {
    /// The coordinator `name` and its group, past the quiet start.
    async fn start(name: &str) -> Self {
        let coordinator = Coordinator::start(name, Spec::default()).await;
        let operator = coordinator.operator();
        operator
            .put_group(&Group::new(GROUP, &[PACKAGE]).max_updating(2))
            .await;
        coordinator.at(LATER);
        Self {
            coordinator,
            operator,
        }
    }

    /// The host `id`, enrolled into the group.
    async fn host(&self, id: &str) -> Host {
        self.coordinator.enroll_linux(id, GROUP).await
    }

    /// Sets the desired version of [`PACKAGE`] to `version`, its release's digest all `c`.
    async fn want(&self, version: &str, c: char) {
        self.operator
            .deploy(PACKAGE, version, service_release(PACKAGE, c), GROUP)
            .await;
    }

    /// The order in the reply to a heartbeat of `host` that runs `runs`, announcing `forced-v1`
    /// when `forced_v1`, and every other feature a daemon of this release announces.
    async fn beat(&self, host: &Host, runs: Runs, forced_v1: bool) -> Option<Said> {
        let mut daemon = host.daemon().running(runs);
        if !forced_v1 {
            daemon = daemon.without_feature(FORCED_V1);
        }
        said(&host.report(&self.coordinator, &daemon).await)
    }

    /// [`Rig::beat`] of a host that runs [`PACKAGE`] 1.0, healthy, with no update.
    async fn behind(&self, host: &Host, forced_v1: bool) -> Option<Said> {
        self.beat(host, Runs::new(PACKAGE, "1.0"), forced_v1).await
    }

    /// A force of [`PACKAGE`] to `version` on `hosts`.
    async fn force(&self, version: &str, hosts: &[&Host]) -> proto::ForceResponse {
        let ids: Vec<&str> = hosts.iter().map(|host| host.id.as_str()).collect();
        self.operator.force(PACKAGE, version, &ids).await
    }
}

/// A force the host was ordered stands while its daemon's heartbeats do not announce `forced-v1`:
/// no reply carries it; each such heartbeat is answered with the update to the forced version, the
/// hooked order the update plan sends. The force is sent in the reply to the first heartbeat that
/// announces `forced-v1` again, and at each heartbeat after until the host takes it. (The force a
/// farm Mac took hours after it was called was such a pending force.)
#[tokio::test]
async fn a_pending_force_is_held_without_forced_v1_and_sent_once_announced() {
    let rig = Rig::start("force-held-for-feature").await;
    let h1 = rig.host("h1").await;
    assert_eq!(rig.behind(&h1, true).await, None, "no desired version yet");
    rig.want("2.0", 'a').await;
    let forced = rig.force("2.0", &[&h1]).await;
    assert_eq!(
        forced.targeted, 1,
        "the force orders h1, which announced forced-v1"
    );
    assert_eq!(skipped(&forced), Vec::new(), "the force skips no host");

    for beat in 1..=BEATS {
        assert_eq!(
            rig.behind(&h1, false).await,
            order("update", "2.0"),
            "heartbeat {beat} of h1 without forced-v1: the hooked update to 2.0, not the force"
        );
    }
    for beat in 1..=BEATS {
        assert_eq!(
            rig.behind(&h1, true).await,
            order("force", "2.0"),
            "heartbeat {beat} of h1 with forced-v1 again: the standing force is sent"
        );
    }
}

/// A host whose daemon did not announce `forced-v1` when the force was called is skipped as
/// `daemon_too_old`, and the force never orders it, not even once a later heartbeat announces the
/// feature: the hosts a force orders are fixed when it is called. The force set the group's
/// desired version, so the host is ordered that version by the update plan, with its hook, as any
/// host behind is.
#[tokio::test]
async fn a_host_without_forced_v1_when_forced_is_skipped_and_never_forced() {
    let rig = Rig::start("force-skips-old-daemon").await;
    let h1 = rig.host("h1").await;
    assert_eq!(rig.behind(&h1, false).await, None, "no desired version yet");
    rig.want("2.0", 'a').await;
    let forced = rig.force("2.0", &[&h1]).await;
    assert_eq!(forced.targeted, 0, "the force orders no host");
    assert_eq!(
        skipped(&forced),
        vec![("h1".to_owned(), "daemon_too_old".to_owned())],
        "h1 is skipped as daemon_too_old"
    );

    assert_eq!(
        rig.behind(&h1, false).await,
        order("update", "2.0"),
        "h1 is ordered the update to the version the force set, not the force"
    );
    for beat in 1..=BEATS {
        let reply = rig.behind(&h1, true).await;
        assert!(
            !is_force_of(&reply, "2.0"),
            "heartbeat {beat} of h1 with forced-v1: the force is not sent (got {reply:?})"
        );
    }
}

/// A force that no heartbeat could take yet (the host, without `forced-v1`, is ordered the hooked
/// update to the forced version instead) ends when a new desired version is set in the group: the
/// host, once its heartbeats announce `forced-v1` again, is ordered the new version by the update
/// plan and never the force.
#[tokio::test]
async fn a_force_superseded_by_a_new_desired_version_is_never_sent() {
    let rig = Rig::start("force-superseded-by-set").await;
    let h1 = rig.host("h1").await;
    assert_eq!(rig.behind(&h1, true).await, None, "no desired version yet");
    rig.want("2.0", 'a').await;
    assert_eq!(
        rig.force("2.0", &[&h1]).await.targeted,
        1,
        "the force orders h1"
    );
    for beat in 1..=BEATS {
        assert_eq!(
            rig.behind(&h1, false).await,
            order("update", "2.0"),
            "heartbeat {beat} of h1 without forced-v1: the force is held, the hooked update sent"
        );
    }

    rig.want("3.0", 'b').await;
    assert_eq!(
        rig.behind(&h1, true).await,
        order("update", "3.0"),
        "once 3.0 is desired h1 is ordered the update to 3.0"
    );
    for beat in 1..=BEATS {
        let reply = rig.behind(&h1, true).await;
        assert!(
            !is_force_of(&reply, "2.0"),
            "heartbeat {beat} after 3.0 was set: the ended force is not sent (got {reply:?})"
        );
    }
    let status = rig.operator.status(PACKAGE).await;
    let desired: Vec<&str> = status
        .services
        .iter()
        .filter(|one| one.service == PACKAGE)
        .filter_map(|one| one.desired.as_ref())
        .map(|desired| desired.version.as_str())
        .collect();
    assert_eq!(desired, vec!["3.0"], "the group's desired version is 3.0");
}

/// A second force called before any heartbeat took the first replaces it: the host is sent the
/// second force's version, at every heartbeat until it takes it, and never the first's.
#[tokio::test]
async fn a_second_force_before_delivery_replaces_the_first() {
    let rig = Rig::start("force-replaced").await;
    let h1 = rig.host("h1").await;
    assert_eq!(rig.behind(&h1, true).await, None, "no desired version yet");
    rig.want("2.0", 'a').await;
    rig.want("3.0", 'b').await;
    assert_eq!(
        rig.force("2.0", &[&h1]).await.targeted,
        1,
        "the first force orders h1"
    );
    assert_eq!(
        rig.force("3.0", &[&h1]).await.targeted,
        1,
        "the second force orders h1"
    );

    for beat in 1..=BEATS {
        assert_eq!(
            rig.behind(&h1, true).await,
            order("force", "3.0"),
            "heartbeat {beat}: h1 is sent the second force, to 3.0, never the first"
        );
    }
}

/// A force of the version a host runs but failed to start (its last update, to that version,
/// failed) is sent to it: the host is not settled there (komira-ai/hostkeeper#636; before it, such
/// a force was taken as done and stood unsent). A host that runs the version healthy, with no
/// failure of it, is skipped as `already_runs_version` and sent nothing.
#[tokio::test]
async fn a_force_of_a_version_a_host_failed_at_is_sent_and_a_settled_host_skipped() {
    let rig = Rig::start("force-failed-version").await;
    let failed = rig.host("h1").await;
    let settled = rig.host("h2").await;
    rig.want("2.0", 'a').await;
    // What the coordinator answers before the force is not this test's: the hosts only report.
    rig.beat(&failed, failed_at_two(), true).await;
    rig.beat(&settled, settled_at_two(), true).await;

    let forced = rig.force("2.0", &[&failed, &settled]).await;
    assert_eq!(
        forced.targeted, 1,
        "the force orders h1, which failed at 2.0, alone"
    );
    assert_eq!(
        skipped(&forced),
        vec![("h2".to_owned(), "already_runs_version".to_owned())],
        "h2, settled at 2.0, is skipped"
    );
    for beat in 1..=BEATS {
        assert_eq!(
            rig.beat(&failed, failed_at_two(), true).await,
            order("force", "2.0"),
            "heartbeat {beat} of h1, still failed at 2.0: the force is sent"
        );
        assert_eq!(
            rig.beat(&settled, settled_at_two(), true).await,
            None,
            "heartbeat {beat} of h2, settled at 2.0: nothing is sent"
        );
    }
}
