//! The alerts of the hosts' services: `service_unhealthy` from when each service became unhealthy
//! and `service_crash_loop` from its restarts, each at its threshold and one second before it,
//! with the severity, the message and the suppressions they carry, and an outage of a group raised
//! once. Pure: what the hosts said, the seconds and the time are given.

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::{CRITICAL_AFTER_SECS, GROUP_OUTAGE_HOSTS};
use crate::alerts::log_alerts::HealthFacts;
use crate::alerts::{Alert, At, EnrollmentFacts, Kind, Said, Subject, Thresholds, derive};
use crate::fleet::{Fleet, QUIET_START};
use crate::maintenance_calls_tests::{host_at, run_of};
use crate::maintenance_runs::{Kind as RunKind, Step};
use crate::ops::OpsState;
use crate::service_health::{ServiceSaid, Services};
use crate::testutil::{kbf_services, secs};

/// The unix time of the observations of these tests.
const UNIX: u64 = 1_800_000_000;

/// The service the hosts run.
const AGENT: &str = "js-agent";

/// The host `name`.
fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// A service that is `health`, with no reason, body or restarts, and not updating.
fn said(health: agent::Health) -> ServiceSaid {
    ServiceSaid {
        health,
        reason: None,
        body: None,
        restarts: None,
        moving: false,
    }
}

/// The job agent unhealthy as the incident's was: its health URL answered `503 not placeable`.
fn not_placeable() -> ServiceSaid {
    ServiceSaid {
        reason: Some("health_url_status".to_owned()),
        body: Some("503 not placeable: memory short".to_owned()),
        ..said(agent::Health::Unhealthy)
    }
}

/// A service whose units restarted `recent` times in the last 10 minutes, `count` in all.
fn restarting(recent: u32, count: u32, last_result: &str, exit_status: Option<i32>) -> ServiceSaid {
    ServiceSaid {
        restarts: Some(agent::ServiceRestarts {
            count,
            recent,
            last_result: last_result.to_owned(),
            exit_status,
        }),
        ..said(agent::Health::Unhealthy)
    }
}

/// What the hosts said of [`AGENT`]: each host, its word, and the second it became unhealthy
/// (none when the store holds none).
struct Heard {
    services: BTreeMap<HostId, Services>,
    since: BTreeMap<HostId, BTreeMap<String, u64>>,
    groups: BTreeMap<HostId, String>,
}

impl Heard {
    fn new() -> Self {
        Self {
            services: BTreeMap::new(),
            since: BTreeMap::new(),
            groups: BTreeMap::new(),
        }
    }

    /// `name` said `word` of [`AGENT`], unhealthy since `since`.
    fn host(mut self, name: &str, word: ServiceSaid, since: Option<u64>) -> Self {
        self.services
            .insert(host(name), [(AGENT.to_owned(), word)].into());
        if let Some(since) = since {
            self.since
                .insert(host(name), [(AGENT.to_owned(), since)].into());
        }
        self
    }

    /// `name` is in the group `group`.
    fn in_group(mut self, name: &str, group: &str) -> Self {
        self.groups.insert(host(name), group.to_owned());
        self
    }

    fn facts(self) -> EnrollmentFacts {
        EnrollmentFacts {
            health: HealthFacts {
                read: true,
                services: self.services,
                unhealthy_since: self.since,
                groups: self.groups,
                ..HealthFacts::default()
            },
            ..EnrollmentFacts::default()
        }
    }
}

/// The alerts of `heard` over `ops` at [`UNIX`], with `thresholds`.
fn derived_with(ops: &OpsState, heard: Heard, thresholds: &Thresholds) -> Vec<Alert> {
    derive(
        &Fleet::new(Duration::ZERO, QUIET_START),
        ops,
        &kbf_services(),
        &heard.facts(),
        At {
            now: secs(1_000),
            unix: UNIX,
        },
        thresholds,
    )
}

/// The alerts of `heard` at [`UNIX`], with the default thresholds.
fn derived(heard: Heard) -> Vec<Alert> {
    derived_with(&OpsState::default(), heard, &Thresholds::default())
}

/// The subject of an alert of `kind` about [`AGENT`] on `name`.
fn on(kind: Kind, name: &str) -> Subject {
    Subject {
        service: AGENT.to_owned(),
        host: name.to_owned(),
        ..Subject::of(kind)
    }
}

/// The subjects of `alerts`.
fn subjects(alerts: &[Alert]) -> Vec<Subject> {
    alerts.iter().map(|alert| alert.subject.clone()).collect()
}

/// Proves: a service unhealthy for exactly `--alert-unhealthy-secs` (600 s by default) is one
/// `service_unhealthy` alert of its host and service, a warning whose message says for how long,
/// the observer's reason and the health URL's reply; one second less raises nothing.
///
/// Catches: an alert raised on the first unhealthy beat (every restart of a service would page),
/// a threshold compared with `>` that waits one observation more, and a message that drops the
/// reply that says why the job agent is not placeable.
#[test]
fn a_service_unhealthy_for_the_threshold_is_a_warning_that_says_why() {
    let alerts = derived(Heard::new().host("d1", not_placeable(), Some(UNIX - 600)));
    assert_eq!(
        alerts,
        vec![Alert {
            subject: on(Kind::ServiceUnhealthy, "d1"),
            message: "d1: js-agent has been unhealthy for 10 minutes (health_url_status): \
                      \"503 not placeable: memory short\""
                .to_owned(),
            said: Said {
                severity: Some(proto::AlertSeverity::Warning),
                ..Said::default()
            },
        }]
    );
    assert_eq!(
        derived(Heard::new().host("d1", not_placeable(), Some(UNIX - 599))),
        Vec::new()
    );
}

/// Proves: a service unhealthy for 30 minutes is critical, and for one second less a warning; one
/// unhealthy for a minute with no reason and no body says only for how long.
///
/// Catches: a severity that never rises, one that rises early, and a message with an empty
/// reason's parentheses.
#[test]
fn a_service_unhealthy_for_30_minutes_is_critical() {
    let severity = |since: u64| {
        derived_with(
            &OpsState::default(),
            Heard::new().host("d1", not_placeable(), Some(since)),
            &Thresholds::default(),
        )
        .into_iter()
        .map(|alert| alert.said.severity)
        .collect::<Vec<_>>()
    };
    assert_eq!(
        severity(UNIX - CRITICAL_AFTER_SECS),
        vec![Some(proto::AlertSeverity::Critical)]
    );
    assert_eq!(
        severity(UNIX - CRITICAL_AFTER_SECS + 1),
        vec![Some(proto::AlertSeverity::Warning)]
    );
    let quick = Thresholds {
        unhealthy_secs: 60,
        ..Thresholds::default()
    };
    let bare = derived_with(
        &OpsState::default(),
        Heard::new().host("d1", said(agent::Health::Unhealthy), Some(UNIX - 61)),
        &quick,
    );
    assert_eq!(
        bare.iter()
            .map(|alert| alert.message.as_str())
            .collect::<Vec<_>>(),
        ["d1: js-agent has been unhealthy for 1 minute"]
    );
}

/// Proves: nothing is raised for a service the store holds a second of but whose last word is
/// healthy, absent or not given, or that is updating; nor for an unhealthy service the store holds
/// no second of.
///
/// Catches: an alert that outlives the service's recovery until the store catches up, an update's
/// own window raised as an outage, and an alert with no start to count from.
#[test]
fn only_a_service_unhealthy_now_and_not_updating_is_counted() {
    let old = Some(UNIX - 3_600);
    for word in [
        said(agent::Health::Healthy),
        said(agent::Health::Absent),
        said(agent::Health::Unspecified),
        ServiceSaid {
            moving: true,
            ..not_placeable()
        },
    ] {
        assert_eq!(
            derived(Heard::new().host("d1", word.clone(), old)),
            Vec::new(),
            "{word:?}"
        );
    }
    assert_eq!(
        derived(Heard::new().host("d1", not_placeable(), None)),
        Vec::new()
    );
}

/// Proves: a host in its turn of a maintenance run (draining, a repair cordon's stop included)
/// raises no `service_unhealthy`, and one whose turn is done, or another host, does; a crash loop
/// is raised in a turn all the same.
///
/// Catches: a drained job agent's planned unhealth paged as an outage, and a suppression that
/// leaks to the hosts of the run that are not in their turn.
#[test]
fn a_host_in_its_maintenance_turn_raises_no_service_unhealthy() {
    let turn = |step: Step| {
        let mut ops = OpsState::default();
        ops.maintenance_runs = vec![run_of(
            "run-1",
            vec![host_at("d1", "web", step, UNIX, &[RunKind::Linux])],
        )];
        ops
    };
    let heard = || {
        Heard::new()
            .host("d1", not_placeable(), Some(UNIX - 900))
            .host("d2", not_placeable(), Some(UNIX - 900))
    };
    let kinds = |ops: &OpsState| subjects(&derived_with(ops, heard(), &Thresholds::default()));
    assert_eq!(
        kinds(&turn(Step::Draining)),
        vec![on(Kind::ServiceUnhealthy, "d2")]
    );
    assert_eq!(
        kinds(&turn(Step::Done)),
        vec![
            on(Kind::ServiceUnhealthy, "d1"),
            on(Kind::ServiceUnhealthy, "d2")
        ]
    );
    let looping = derived_with(
        &turn(Step::Draining),
        Heard::new().host("d1", restarting(6, 6, "", None), None),
        &Thresholds::default(),
    );
    assert_eq!(subjects(&looping), vec![on(Kind::ServiceCrashLoop, "d1")]);
}

/// Proves: when 3 hosts of a group, half or more of those of the group that run the service, are
/// unhealthy past the threshold, one alert of the group stands in place of theirs, naming the count,
/// critical when any of them is; 2 such hosts, or 3 of 7, are raised one by one; hosts in no group
/// are counted together.
///
/// Catches: a lease-server outage that floods the console with one alert per job agent, a group
/// alert raised for a few bad hosts of a large group, and two groups' hosts counted together.
#[test]
fn an_outage_of_half_a_group_is_one_alert_of_the_group() {
    let group = |count: usize, of: usize| {
        let mut heard = Heard::new();
        for n in 0..of {
            let name = format!("w{n}");
            let word = if n < count {
                not_placeable()
            } else {
                said(agent::Health::Healthy)
            };
            let since = if n == 0 { UNIX - 1_800 } else { UNIX - 700 };
            heard = heard
                .host(&name, word, (n < count).then_some(since))
                .in_group(&name, "web");
        }
        heard.host("x1", not_placeable(), Some(UNIX - 700))
    };
    assert_eq!(
        derived(group(GROUP_OUTAGE_HOSTS, 6)),
        vec![
            Alert {
                subject: Subject {
                    service: AGENT.to_owned(),
                    group: "web".to_owned(),
                    ..Subject::of(Kind::ServiceUnhealthy)
                },
                message: "js-agent is unhealthy on 3 of the 6 hosts of web that run it \
                          (health_url_status): \"503 not placeable: memory short\""
                    .to_owned(),
                said: Said {
                    severity: Some(proto::AlertSeverity::Critical),
                    ..Said::default()
                },
            },
            Alert {
                subject: on(Kind::ServiceUnhealthy, "x1"),
                message: "x1: js-agent has been unhealthy for 11 minutes (health_url_status): \
                          \"503 not placeable: memory short\""
                    .to_owned(),
                said: Said {
                    severity: Some(proto::AlertSeverity::Warning),
                    ..Said::default()
                },
            },
        ]
    );
    assert_eq!(
        subjects(&derived(group(2, 2))),
        vec![
            on(Kind::ServiceUnhealthy, "w0"),
            on(Kind::ServiceUnhealthy, "w1"),
            on(Kind::ServiceUnhealthy, "x1")
        ]
    );
    assert_eq!(subjects(&derived(group(3, 7))).len(), 4);
    let nowhere = Heard::new()
        .host("y1", said(agent::Health::Unhealthy), Some(UNIX - 700))
        .host("y2", said(agent::Health::Unhealthy), Some(UNIX - 700))
        .host("y3", said(agent::Health::Unhealthy), Some(UNIX - 700));
    assert_eq!(
        derived(nowhere)
            .iter()
            .map(|alert| (alert.subject.clone(), alert.message.as_str()))
            .collect::<Vec<_>>(),
        vec![(
            Subject {
                service: AGENT.to_owned(),
                ..Subject::of(Kind::ServiceUnhealthy)
            },
            "js-agent is unhealthy on 3 of the 3 hosts in no host group that run it"
        )]
    );
}

/// Proves: a service whose units restarted more than `--alert-restarts` (5 by default) times in
/// the last 10 minutes is one critical `service_crash_loop`, whose message gives the count, the
/// counter, the last result and the exit status it has; 5 restarts raise nothing, nor does a
/// service whose manager gives no count; with the threshold at 0 a single restart is a loop.
///
/// Catches: a loop counted from the lifetime counter (a host up for months with a few restarts
/// would page), a threshold compared with `>=`, and a message that drops why the unit died.
#[test]
fn more_restarts_than_the_threshold_in_10_minutes_are_a_critical_crash_loop() {
    let alerts = derived(Heard::new().host("d1", restarting(6, 89, "exit-code", Some(1)), None));
    assert_eq!(
        alerts,
        vec![Alert {
            subject: on(Kind::ServiceCrashLoop, "d1"),
            message: "d1: js-agent restarted 6 times in the last 10 minutes (89 in all; last \
                      result exit-code, exit status 1)"
                .to_owned(),
            said: Said::default(),
        }]
    );
    assert_eq!(
        derived(Heard::new().host("d1", restarting(5, 89, "exit-code", Some(1)), None)),
        Vec::new()
    );
    assert_eq!(
        derived(Heard::new().host("d1", not_placeable(), None)),
        Vec::new()
    );
    let any = Thresholds {
        restarts: 0,
        ..Thresholds::default()
    };
    let once = derived_with(
        &OpsState::default(),
        Heard::new().host("d1", restarting(1, 1, "", None), None),
        &any,
    );
    assert_eq!(
        once.iter()
            .map(|alert| alert.message.as_str())
            .collect::<Vec<_>>(),
        ["d1: js-agent restarted 1 time in the last 10 minutes (1 in all)"]
    );
    let signalled = derived(Heard::new().host("d1", restarting(7, 7, "", Some(-1)), None));
    assert_eq!(
        signalled
            .iter()
            .map(|alert| alert.message.as_str())
            .collect::<Vec<_>>(),
        ["d1: js-agent restarted 7 times in the last 10 minutes (7 in all, exit status -1)"]
    );
}
