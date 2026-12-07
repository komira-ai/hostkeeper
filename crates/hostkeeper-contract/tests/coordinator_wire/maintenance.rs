//! Scheduled maintenance of a group of Macs that each carry a service and a configuration
//! package, as the coordinator's wire shows it: the Macs are stand-in hosts that heartbeat the
//! maintenance report of a Mac and the health of their services; the operator schedules a run over
//! the group; what each Mac is sent (a `maintain` order or nothing) and what `Maintenance.Get`
//! says of each turn is all the tests assert on.
//!
//! The coordinator counts a Mac as serving, for the group's `min_serving`, only while it is live,
//! no service of it reports unhealthy and it is in no turn. A configuration package has no run
//! unit and no health URL; the daemon reports it healthy (and reported it unhealthy until
//! komira-ai/hostkeeper#592), so a Mac that carries one is served by the same rule as any other.

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::{
    MaintenanceHostStep, MaintenanceSkip, MaintenanceState,
};

use crate::support::*;

/// The host group of the Macs.
const GROUP: &str = "macs";

/// The service each Mac runs.
const SERVICE: &str = "svc";

/// The configuration package each Mac carries (no run unit, no health URL).
const CONFIG: &str = "cfg";

/// A coordinator that holds the group [`GROUP`] and the Macs enrolled into it, each running
/// [`SERVICE`] and [`CONFIG`] at the version the group wants.
struct Macs {
    coordinator: Coordinator,
    operator: Api,
    hosts: Vec<Host>,
}

/// The turn record a Mac's daemon reports of `run_id`, taken by `order_id`, at `step`.
fn record(
    run_id: &str,
    order_id: &str,
    step: agent::MaintenanceStep,
) -> agent::MaintenanceRunState {
    agent::MaintenanceRunState {
        run_id: run_id.to_owned(),
        order_id: order_id.to_owned(),
        step: step as i32,
        applied: if step == agent::MaintenanceStep::Done {
            vec![agent::MaintenanceKind::Macos as i32]
        } else {
            Vec::new()
        },
        halted_reason: String::new(),
    }
}

/// What the Mac `mac` says in a heartbeat: its service healthy, its configuration package with the
/// health `config`, and its maintenance report with a macOS update due (none once its turn is
/// reported done) and `turn` as the run it holds.
fn says(mac: &Host, config: agent::Health, turn: Option<agent::MaintenanceRunState>) -> Daemon {
    let done = turn
        .as_ref()
        .is_some_and(|held| held.step == agent::MaintenanceStep::Done as i32);
    let due: &[(&str, &str)] = if done { &[] } else { &[("26.0", "26.1")] };
    let report = agent::MaintenanceReport {
        run: turn,
        ..mac_report("26.0", due)
    };
    mac.daemon()
        .running(Runs::new(SERVICE, "1.0"))
        .running(Runs::new(CONFIG, "1.0").health(config))
        .maintenance(report)
}

/// Asserts that `reply`, the answer to a heartbeat of `who`, is the `maintain` that starts the
/// turn of `run_id` (action `RUN`, try 1, the kind `macos`, the first order id of the run) and
/// returns its order id.
fn started(reply: &agent::HeartbeatResponse, who: &str, run_id: &str) -> String {
    assert_eq!(
        said(reply),
        Some(("maintain", String::new(), run_id.to_owned())),
        "{who}: the reply must carry the maintain order of run {run_id}"
    );
    let order = reply.order.as_ref().expect("the reply carries an order");
    let maintain = maintain_of(reply).expect("the order is a maintain");
    assert_eq!(
        maintain.action(),
        agent::MaintainAction::Run,
        "{who}: the maintain order must start the turn (action RUN)"
    );
    assert_eq!(
        maintain.kinds,
        vec![agent::MaintenanceKind::Macos as i32],
        "{who}: the maintain order must carry the macOS update that is due"
    );
    assert_eq!(
        order.order_id,
        format!("maintain-{run_id}"),
        "{who}: the order id of the first offer of run {run_id}"
    );
    assert_eq!(order.r#try, 1, "{who}: the first try of the order");
    order.order_id.clone()
}

/// Asserts that `reply`, the answer to a heartbeat of `who`, carries no order, with `why` as
/// what that means.
fn no_order(reply: &agent::HeartbeatResponse, who: &str, why: &str) {
    assert_eq!(said(reply), None, "{who}: {why}");
}

/// `expected` as `Maintenance.Get` lists a run's hosts: node id and step, in node-id order.
fn steps(expected: &[(&str, MaintenanceHostStep)]) -> Vec<(String, MaintenanceHostStep)> {
    expected
        .iter()
        .map(|(id, step)| ((*id).to_owned(), *step))
        .collect()
}

impl Macs {
    /// A coordinator past its quiet start whose group [`GROUP`] lists [`SERVICE`] and [`CONFIG`],
    /// both wanted at 1.0, with the maintenance table `min_serving` and `batch`, and a Mac
    /// enrolled into it for each of `ids`.
    async fn start(name: &str, min_serving: u32, batch: u32, ids: &[&str]) -> Macs {
        let coordinator = Coordinator::start(name, Spec::default()).await;
        let operator = coordinator.operator();
        let table = proto::MaintenancePolicy {
            batch: Some(batch),
            min_serving: Some(min_serving),
            ..proto::MaintenancePolicy::default()
        };
        operator
            .put_group(&Group::new(GROUP, &[SERVICE, CONFIG]).maintenance(table))
            .await;
        let mut hosts = Vec::new();
        for id in ids {
            hosts.push(coordinator.enroll_mac(id, GROUP).await);
        }
        coordinator.at(LATER);
        operator
            .deploy(SERVICE, "1.0", service_release(SERVICE, 'a'), GROUP)
            .await;
        operator
            .deploy(CONFIG, "1.0", config_release(CONFIG, 'b'), GROUP)
            .await;
        Macs {
            coordinator,
            operator,
            hosts,
        }
    }

    /// The Mac at index `mac` heartbeats, its configuration package with the health `config` and
    /// holding the turn `turn`.
    async fn beat(
        &self,
        mac: usize,
        config: agent::Health,
        turn: Option<agent::MaintenanceRunState>,
    ) -> agent::HeartbeatResponse {
        let host = &self.hosts[mac];
        host.report(&self.coordinator, &says(host, config, turn))
            .await
    }

    /// The Mac at index `mac` heartbeats as the daemon does since #592: every service healthy,
    /// holding no turn.
    async fn beat_healthy(&self, mac: usize) -> agent::HeartbeatResponse {
        self.beat(mac, agent::Health::Healthy, None).await
    }

    /// Each Mac heartbeats once with its configuration package at `config` and is sent no order,
    /// no run being scheduled: the coordinator has now heard every Mac.
    async fn hear_all(&self, config: agent::Health) {
        for (mac, host) in self.hosts.iter().enumerate() {
            let reply = self.beat(mac, config, None).await;
            no_order(
                &reply,
                &host.id,
                "no run is scheduled, so there is nothing to order",
            );
        }
    }

    /// The operator schedules a run of every kind that is due over the group, every Mac of which
    /// it may take (`take_last_host`); the coordinator's answer.
    async fn schedule(&self) -> proto::ScheduleMaintenanceResponse {
        self.operator
            .try_schedule(proto::ScheduleMaintenanceRequest {
                host_group: GROUP.to_owned(),
                take_last_host: true,
                ..proto::ScheduleMaintenanceRequest::default()
            })
            .await
            .unwrap_or_else(|status| panic!("Maintenance.Schedule of {GROUP}: {status}"))
    }

    /// Schedules the run, and asserts that it holds every Mac, each waiting for its turn with the
    /// macOS update due and left out for no reason; the run's id.
    async fn schedule_all(&self) -> String {
        let scheduled = self.schedule().await;
        let run = scheduled.run.expect("the run");
        assert_eq!(
            run.host_count as usize,
            self.hosts.len(),
            "the run must hold every Mac of the group, none left out"
        );
        for host in &scheduled.hosts {
            assert_eq!(
                (host.step(), host.skipped_because(), host.kinds.clone()),
                (
                    MaintenanceHostStep::Waiting,
                    MaintenanceSkip::Unspecified,
                    vec![agent::MaintenanceKind::Macos as i32]
                ),
                "{}: a Mac with a service and a configuration package waits for its turn of the macOS update, skipped for no reason",
                host.host_id
            );
        }
        let held: Vec<&str> = scheduled
            .hosts
            .iter()
            .map(|host| host.host_id.as_str())
            .collect();
        let ids: Vec<&str> = self.hosts.iter().map(|host| host.id.as_str()).collect();
        assert_eq!(held, ids, "the hosts of the run are the Macs of the group");
        run.id
    }

    /// The step of each host of run `run_id` as `Maintenance.Get` says it.
    async fn turns(&self, run_id: &str) -> Vec<(String, MaintenanceHostStep)> {
        self.operator
            .maintenance_run(run_id)
            .await
            .hosts
            .iter()
            .map(|host| (host.host_id.clone(), host.step()))
            .collect()
    }

    /// Where run `run_id` stands as `Maintenance.Get` says it.
    async fn state(&self, run_id: &str) -> MaintenanceState {
        self.operator
            .maintenance_run(run_id)
            .await
            .run
            .expect("the run")
            .state()
    }

    /// The Mac at index `mac` heartbeats, healthy, and is sent the order that starts its turn of
    /// `run_id`; its order id.
    async fn start_turn(&self, mac: usize, run_id: &str) -> String {
        let reply = self.beat_healthy(mac).await;
        started(&reply, &self.hosts[mac].id, run_id)
    }

    /// The Mac at index `mac`, which was sent the order `order_id`, reports its turn of `run_id`
    /// staging, applying and done; it is sent nothing at any of the three heartbeats, and
    /// `Maintenance.Get` shows each step in turn.
    async fn finish_turn(&self, mac: usize, run_id: &str, order_id: &str) {
        let who = self.hosts[mac].id.clone();
        for (step, shown) in [
            (
                agent::MaintenanceStep::Staging,
                MaintenanceHostStep::Staging,
            ),
            (
                agent::MaintenanceStep::Applying,
                MaintenanceHostStep::Applying,
            ),
            (agent::MaintenanceStep::Done, MaintenanceHostStep::Done),
        ] {
            let reply = self
                .beat(
                    mac,
                    agent::Health::Healthy,
                    Some(record(run_id, order_id, step)),
                )
                .await;
            no_order(
                &reply,
                &who,
                "a Mac whose daemon reports its turn is not sent the order again",
            );
            let turn = self
                .turns(run_id)
                .await
                .into_iter()
                .find(|(id, _)| *id == who)
                .map(|(_, step)| step);
            assert_eq!(
                turn,
                Some(shown),
                "{who}: Maintenance.Get must show the step its daemon reported"
            );
        }
    }
}

/// Proves: with `min_serving` 0 and a batch of 1, three Macs that each run a service and carry a
/// configuration package, all reporting healthy as the daemon reports them, are all in the
/// scheduled run, none skipped; their turns start one after another, each Mac sent the `maintain`
/// order (`RUN`, try 1, the macOS update) only once the Mac before it has reported its turn done,
/// and the run is done when the last Mac reports done.
///
/// Catches: a Mac with a configuration package that is left out of the run or never ordered, a
/// turn that does not start although every Mac serves, hosts of a group started past its batch,
/// and a run that is not done once every turn is.
#[tokio::test]
async fn every_mac_with_a_config_package_takes_its_turn_at_min_serving_zero() {
    let macs = Macs::start("maint-macs-min-serving-0", 0, 1, &["mac1", "mac2", "mac3"]).await;
    macs.hear_all(agent::Health::Healthy).await;
    let run_id = macs.schedule_all().await;
    assert_eq!(
        macs.state(&run_id).await,
        MaintenanceState::Running,
        "the run has hosts to take"
    );

    let first = macs.start_turn(0, &run_id).await;
    for waiting in [1, 2] {
        let reply = macs.beat_healthy(waiting).await;
        no_order(
            &reply,
            &macs.hosts[waiting].id,
            "mac1 is in its turn and the batch is 1: the next Mac waits",
        );
    }
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Staging),
            ("mac2", MaintenanceHostStep::Waiting),
            ("mac3", MaintenanceHostStep::Waiting),
        ]),
        "mac1 is staging; the other Macs wait"
    );
    macs.finish_turn(0, &run_id, &first).await;

    let second = macs.start_turn(1, &run_id).await;
    let reply = macs.beat_healthy(2).await;
    no_order(
        &reply,
        "mac3",
        "mac2 is in its turn and the batch is 1: mac3 waits",
    );
    macs.finish_turn(1, &run_id, &second).await;

    let third = macs.start_turn(2, &run_id).await;
    macs.finish_turn(2, &run_id, &third).await;

    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Done),
            ("mac2", MaintenanceHostStep::Done),
            ("mac3", MaintenanceHostStep::Done),
        ]),
        "every Mac's turn is done"
    );
    assert_eq!(
        macs.state(&run_id).await,
        MaintenanceState::Done,
        "the run is done when every Mac's turn is"
    );
}

/// Proves: with `min_serving` 1, a batch of 2 and two Macs that each carry a configuration
/// package, the first Mac's turn starts (both Macs serve), and while it is in its turn the second
/// Mac is sent no order and `Maintenance.Get` shows it waiting although the batch has room: taking
/// it would leave the group with no Mac serving, below its `min_serving`. Once the first Mac
/// reports its turn done the second is sent its `maintain` order, and the run is done when it
/// reports done.
///
/// Catches: a second Mac taken while the first is in its turn, which leaves the group below its
/// `min_serving`; a second Mac never taken after the first is done; a run that does not end.
#[tokio::test]
async fn with_min_serving_one_the_second_mac_starts_only_after_the_first_is_done() {
    let macs = Macs::start("maint-macs-min-serving-1", 1, 2, &["mac1", "mac2"]).await;
    macs.hear_all(agent::Health::Healthy).await;
    let run_id = macs.schedule_all().await;

    let first = macs.start_turn(0, &run_id).await;
    let reply = macs.beat_healthy(1).await;
    no_order(
        &reply,
        "mac2",
        "mac1 is in its turn: with min_serving 1 mac2 must serve until it is done",
    );
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Staging),
            ("mac2", MaintenanceHostStep::Waiting),
        ]),
        "mac1 is staging; mac2 waits although the batch has a free place"
    );
    macs.finish_turn(0, &run_id, &first).await;

    let second = macs.start_turn(1, &run_id).await;
    macs.finish_turn(1, &run_id, &second).await;
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Done),
            ("mac2", MaintenanceHostStep::Done),
        ]),
        "both turns are done"
    );
    assert_eq!(macs.state(&run_id).await, MaintenanceState::Done);
}

/// Proves: with `min_serving` 0, two Macs whose configuration package reports unhealthy (what the
/// daemon sent before #592) are in the run, waiting, and are sent no order at any heartbeat: a Mac
/// with a service reporting unhealthy is not serving, and a group with no Mac serving takes none
/// even at `min_serving` 0. `Maintenance.Get` shows both waiting and the run running. The first
/// Mac then reports its configuration package healthy, and at its next heartbeat it is sent the
/// `maintain` order of the run; the second, still unhealthy, waits behind it.
///
/// Catches: a coordinator that starts a Mac's turn while no Mac of its group serves (the group
/// would have no Mac serving through the turn), and one that keeps a Mac waiting after its
/// services report healthy; the health a Mac reports of its configuration package is the only
/// thing that changes between the two.
#[tokio::test]
async fn macs_with_an_unhealthy_config_package_start_no_turn_at_min_serving_zero() {
    let macs = Macs::start("maint-macs-unhealthy-0", 0, 1, &["mac1", "mac2"]).await;
    macs.hear_all(agent::Health::Unhealthy).await;
    let run_id = macs.schedule_all().await;

    for _ in 0..2 {
        for (mac, host) in macs.hosts.iter().enumerate() {
            let reply = macs.beat(mac, agent::Health::Unhealthy, None).await;
            no_order(
                &reply,
                &host.id,
                "no Mac of the group serves (a service of each is unhealthy): no turn starts",
            );
        }
    }
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Waiting),
            ("mac2", MaintenanceHostStep::Waiting),
        ]),
        "both Macs are in the run and wait"
    );
    assert_eq!(macs.state(&run_id).await, MaintenanceState::Running);

    let reply = macs.beat_healthy(0).await;
    started(&reply, "mac1", &run_id);
    let reply = macs.beat(1, agent::Health::Unhealthy, None).await;
    no_order(
        &reply,
        "mac2",
        "mac1 is in its turn and the batch is 1: mac2 waits",
    );
}

/// Proves: with `min_serving` 1, two Macs whose configuration package reports unhealthy are sent
/// no order; when only the first reports healthy it is still sent none, since two Macs of the
/// group must serve for a turn to start; when the second reports healthy too, the first Mac's
/// next heartbeat is answered with the `maintain` order of the run (the second waits for its
/// place). `Maintenance.Get` shows both waiting until then.
///
/// Catches: a turn started with fewer than `min_serving + 1` Macs of the group serving, and a Mac
/// that is not started once the group serves.
#[tokio::test]
async fn at_min_serving_one_a_mac_starts_only_when_a_second_mac_serves_too() {
    let macs = Macs::start("maint-macs-unhealthy-1", 1, 1, &["mac1", "mac2"]).await;
    macs.hear_all(agent::Health::Unhealthy).await;
    let run_id = macs.schedule_all().await;

    for (mac, host) in macs.hosts.iter().enumerate() {
        let reply = macs.beat(mac, agent::Health::Unhealthy, None).await;
        no_order(
            &reply,
            &host.id,
            "no Mac of the group serves: no turn starts",
        );
    }

    let reply = macs.beat_healthy(0).await;
    no_order(
        &reply,
        "mac1",
        "min_serving 1 needs two Macs serving and only mac1 does",
    );
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Waiting),
            ("mac2", MaintenanceHostStep::Waiting),
        ]),
        "both Macs still wait"
    );

    let reply = macs.beat_healthy(1).await;
    no_order(
        &reply,
        "mac2",
        "mac1 is first in the run: mac2 waits behind it",
    );
    let reply = macs.beat_healthy(0).await;
    started(&reply, "mac1", &run_id);
    assert_eq!(
        macs.turns(&run_id).await,
        steps(&[
            ("mac1", MaintenanceHostStep::Staging),
            ("mac2", MaintenanceHostStep::Waiting),
        ]),
        "mac1's turn started once both Macs served"
    );
}
