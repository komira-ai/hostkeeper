//! The bound of a heartbeat: the service limit and the 16 KiB.

use crate::verdict;
use hostkeeper_link::beat::{DROP_ORDER, MAX_SERVICES_PER_HEARTBEAT};
use hostkeeper_link::{
    ANNOUNCED, BeatOutcome, DeferredReport, Fitted, Health, Heartbeat, LinkError, Liveness,
    MAX_HEARTBEAT_BYTES, Observed, OptionalFact, Outcome, Oversize, Platform, ProbeStep, Reason,
    RecordedService, RemoteLoginProbe, ServiceFacts, fit,
};

use crate::{Rig, recorded, service, update, version};

/// The facts that are never dropped, with a verdict whose detail is `detail_len` bytes.
fn required(name: &str, detail_len: usize) -> ServiceFacts {
    let mut result = verdict(&update("o-1", 1, name, "2.0"), Outcome::Failed);
    result.detail = Some("d".repeat(detail_len));
    ServiceFacts {
        local_halt: None,
        name: service(name),
        version: version("1.0"),
        health: Health::Healthy,
        updating: Some(version("2.0")),
        last_update: Some(result),
        deferred: None,
        health_detail: None,
        observed: None,
        record_try: None,
        installer: None,
        drift: None,
        health_reason: None,
        health_body: None,
        restarts: None,
        deferring: None,
    }
}

fn observed() -> Option<Observed> {
    Some(Observed {
        liveness: Liveness::Running,
        version: Some(version("1.0")),
    })
}

/// `facts` with every optional fact, the health detail `health_len` bytes.
fn with_optional(mut facts: ServiceFacts, health_len: usize) -> ServiceFacts {
    facts.health_detail = Some("h".repeat(health_len));
    facts.deferred = report();
    facts.observed = observed();
    facts
}

fn beat(services: Vec<ServiceFacts>) -> Heartbeat {
    Heartbeat {
        platform: Platform::LinuxX86_64,
        agent_version: version("0.9.0"),
        features: ANNOUNCED.to_vec(),
        services,
        sent_unix: 0,
        renewal: hostkeeper_link::Renewal::default(),
        trusted_root: None,
        installers: Vec::new(),
        repositories: None,
        facts_generation: None,
        remote_login_probe: None,
        full_disk_access: None,
        operator_keys: None,
        ssh: None,
        prerequisites: None,
        bmc: None,
        serial_console: None,
        maintenance: None,
        health: None,
    }
}

/// Catches a fact dropped out of the documented order, a required fact (the service, its
/// version, health and running update, the verdict) dropped, a heartbeat that lost more than it
/// had to, and one sent over the bound. Three sizes: one that fits once the health detail is
/// gone, one that fits only once every optional fact is gone, and one that does not fit.
#[test]
fn heartbeat_over_16_kib_drops_optional_facts_first_in_order_and_refuses_if_still_too_big() {
    assert_eq!(MAX_HEARTBEAT_BYTES, 16 * 1024);
    assert_eq!(
        DROP_ORDER,
        [
            OptionalFact::HostHealthDetail,
            OptionalFact::ServiceHealthBody,
            OptionalFact::RemoteLoginProbe,
            OptionalFact::HealthDetail,
            OptionalFact::DeferralDetail,
            OptionalFact::ObserverDetail,
            OptionalFact::UpdateLogTail,
        ]
    );

    // Within the bound: nothing is dropped.
    let small = beat(vec![with_optional(required("x", 10), 10)]);
    assert_eq!(
        fit(small.clone()),
        Ok(Fitted {
            beat: small,
            dropped: Vec::new(),
        })
    );

    // Over it by the health detail alone: only that is dropped (it holds no probe to drop).
    let whole = with_optional(required("x", 0), MAX_HEARTBEAT_BYTES);
    let mut kept = whole.clone();
    kept.health_detail = None;
    assert_eq!(
        fit(beat(vec![whole])),
        Ok(Fitted {
            beat: beat(vec![kept]),
            dropped: vec![OptionalFact::HealthDetail],
        })
    );

    // The bytes of the required facts, and what the observer's detail adds to them.
    let base = beat(vec![required("x", 0)]).encoded_len();
    let mut with_observed = required("x", 0);
    with_observed.observed = observed();
    let observer = beat(vec![with_observed]).encoded_len() - base;
    assert!(observer >= 2, "{observer}");

    // Required facts that fit only without the observer's detail: everything optional goes.
    let pad = MAX_HEARTBEAT_BYTES - base - observer / 2;
    let fitted = fit(beat(vec![with_optional(required("x", pad), 100)])).expect("it fits");
    // It holds no probe, no host health and no service health body: those groups are passed over.
    assert_eq!(
        fitted.dropped,
        DROP_ORDER[3..6].to_vec(),
        "no probe, host health detail, health body or log tail to drop"
    );
    assert_eq!(fitted.beat, beat(vec![required("x", pad)]));
    assert_eq!(
        fitted.beat.encoded_len(),
        MAX_HEARTBEAT_BYTES - observer / 2
    );

    // Required facts one byte over the bound: refused, never cut.
    let pad = MAX_HEARTBEAT_BYTES - base + 1;
    assert_eq!(
        fit(beat(vec![with_optional(required("x", pad), 100)])),
        Err(Oversize::Bytes {
            len: MAX_HEARTBEAT_BYTES + 1
        })
    );
}

/// `facts` whose verdict carries the end of a hook's standard error.
fn with_log_tail(mut facts: ServiceFacts) -> ServiceFacts {
    if let Some(result) = facts.last_update.as_mut() {
        result.log_tail = vec!["GET /readyz: 503".to_owned(), "cache lock held".to_owned()];
    }
    facts
}

/// Catches the end of a failed step's standard error dropped before the other optional facts
/// (it says why the update failed), kept in a heartbeat over the bound, or dropped when within
/// it: a heartbeat that fits once every other optional fact is gone keeps the lines; one that
/// fits only without them drops them last, listed, and keeps the rest of the verdict.
#[test]
fn the_log_tail_of_an_update_is_dropped_last() {
    let base = beat(vec![required("x", 0)]).encoded_len();
    let tail = beat(vec![with_log_tail(required("x", 0))]).encoded_len() - base;
    let mut with_observed = required("x", 0);
    with_observed.observed = observed();
    let observer = beat(vec![with_observed]).encoded_len() - base;

    // Fits with the lines once the observer's detail is gone.
    let pad = MAX_HEARTBEAT_BYTES - base - tail - observer / 2;
    let fitted = fit(beat(vec![with_optional(
        with_log_tail(required("x", pad)),
        100,
    )]))
    .expect("it fits");
    assert_eq!(fitted.dropped, DROP_ORDER[3..6].to_vec());
    assert_eq!(fitted.beat, beat(vec![with_log_tail(required("x", pad))]));

    // Fits only without the lines.
    let pad = MAX_HEARTBEAT_BYTES - base - tail / 2;
    let fitted = fit(beat(vec![with_optional(
        with_log_tail(required("x", pad)),
        100,
    )]))
    .expect("it fits");
    assert_eq!(fitted.dropped, DROP_ORDER[3..].to_vec());
    let kept = &fitted.beat.services[0];
    assert_eq!(kept.last_update.as_ref().map(|r| r.log_tail.len()), Some(0));
    assert_eq!(fitted.beat, beat(vec![required("x", pad)]));
}

/// A probe of one step whose standard output is `len` bytes.
fn probe(len: usize) -> RemoteLoginProbe {
    RemoteLoginProbe {
        started_unix: 1,
        steps: vec![ProbeStep {
            name: "remote_login_get_before".to_owned(),
            argv: vec![
                "/usr/sbin/systemsetup".to_owned(),
                "-getremotelogin".to_owned(),
            ],
            exit_code: Some(0),
            stdout: "o".repeat(len),
            ..ProbeStep::default()
        }],
    }
}

/// Catches a Mac's Remote Login probe that costs a heartbeat its health detail, or the
/// heartbeat itself: the probe is counted toward the bound, and is the first fact dropped, alone
/// when that is enough.
#[test]
fn a_remote_login_probe_over_the_bound_is_dropped_first_and_alone() {
    // Within the bound with the probe: nothing is dropped, and the probe is counted.
    let mut small = beat(vec![with_optional(required("x", 0), 10)]);
    let without = small.encoded_len();
    small.remote_login_probe = Some(probe(10));
    assert!(small.encoded_len() > without + 10);
    assert_eq!(
        fit(small.clone()),
        Ok(Fitted {
            beat: small,
            dropped: Vec::new(),
        })
    );

    // Over it by the probe: the probe goes, the health detail stays.
    let mut whole = beat(vec![with_optional(required("x", 0), 10)]);
    let kept = whole.clone();
    whole.remote_login_probe = Some(probe(MAX_HEARTBEAT_BYTES));
    assert_eq!(
        fit(whole),
        Ok(Fitted {
            beat: kept,
            dropped: vec![OptionalFact::RemoteLoginProbe],
        })
    );

    // Over it by the probe and by the health detail: both go, the probe first.
    let mut both = beat(vec![with_optional(required("x", 0), MAX_HEARTBEAT_BYTES)]);
    both.remote_login_probe = Some(probe(MAX_HEARTBEAT_BYTES));
    let mut kept = with_optional(required("x", 0), 0);
    kept.health_detail = None;
    assert_eq!(
        fit(both),
        Ok(Fitted {
            beat: beat(vec![kept]),
            dropped: vec![OptionalFact::RemoteLoginProbe, OptionalFact::HealthDetail],
        })
    );
}

/// Catches a heartbeat over the bound sent anyway, or refused without a word: the loop makes no
/// call and logs why.
#[test]
fn a_heartbeat_still_too_big_is_refused_logged_and_not_sent() {
    let rig = Rig::new("size-refused");
    let mut kept = verdict(&update("o-1", 1, "x", "2.0"), Outcome::Failed);
    kept.detail = Some("d".repeat(MAX_HEARTBEAT_BYTES));
    rig.install(vec![RecordedService {
        last_result: Some(kept),
        ..recorded("x", "1.0")
    }]);
    let mut heartbeater = rig.heartbeater();
    let len = match heartbeater.beat_once() {
        BeatOutcome::NotSent(LinkError::TooLarge(Oversize::Bytes { len })) => len,
        other => panic!("{other:?}"),
    };
    assert!(len > MAX_HEARTBEAT_BYTES, "{len}");
    assert!(rig.world.link.calls().is_empty());
    assert_eq!(
        rig.world.log.lines(),
        [format!(
            "error: the heartbeat is not sent: it is {len} bytes with every optional fact \
             dropped, more than 16384"
        )]
    );
}

/// Catches a heartbeat that lists the first services and leaves the others out, or that
/// refuses one at the limit: one service over is refused with no call, the limit is sent whole.
#[test]
fn a_heartbeat_over_the_service_limit_is_refused_not_truncated() {
    assert_eq!(
        MAX_SERVICES_PER_HEARTBEAT,
        hostkeeper_proto::MAX_SERVICES_PER_HEARTBEAT
    );
    let rig = Rig::new("size-services");
    let names: Vec<String> = (0..=MAX_SERVICES_PER_HEARTBEAT)
        .map(|n| format!("s{n}"))
        .collect();
    rig.install(names.iter().map(|name| recorded(name, "1.0")).collect());
    let mut heartbeater = rig.heartbeater();
    assert_eq!(
        heartbeater.beat_once(),
        BeatOutcome::NotSent(LinkError::TooLarge(Oversize::Services { count: 17 }))
    );
    assert!(rig.world.link.calls().is_empty());
    assert_eq!(
        rig.world.log.lines(),
        ["error: the heartbeat is not sent: it lists 17 services, more than 16"]
    );

    rig.world.records.set(
        names[..MAX_SERVICES_PER_HEARTBEAT]
            .iter()
            .map(|name| recorded(name, "1.0"))
            .collect(),
    );
    assert_eq!(heartbeater.beat_once(), BeatOutcome::Sent);
    assert_eq!(rig.world.link.beats()[0].services.len(), 16);
}

fn report() -> Option<DeferredReport> {
    Some(DeferredReport {
        target: version("2.0"),
        reason: Reason::new("drain_bound").expect("a reason"),
        retry_after_secs: 60,
    })
}

/// Catches a bound off by one (a heartbeat of exactly 16384 bytes is sent whole), a drop that
/// goes on after the heartbeat fits (the observer's detail is kept when dropping the deferral
/// detail is enough), bytes counted as characters (an escaped quote is two bytes, an `é` two),
/// and a group dropped from one service only.
#[test]
fn the_bound_is_exact_and_dropping_stops_as_soon_as_the_heartbeat_fits() {
    let base = beat(vec![required("x", 0)]).encoded_len();
    let exact = beat(vec![required("x", MAX_HEARTBEAT_BYTES - base)]);
    assert_eq!(exact.encoded_len(), MAX_HEARTBEAT_BYTES);
    assert_eq!(
        fit(exact.clone()),
        Ok(Fitted {
            beat: exact,
            dropped: Vec::new(),
        })
    );

    // Fits once the deferral detail is gone, with the observer's detail kept.
    let mut observed_only = required("x", 0);
    observed_only.observed = observed();
    let pad = MAX_HEARTBEAT_BYTES - beat(vec![observed_only]).encoded_len();
    let fitted = fit(beat(vec![with_optional(required("x", pad), 10)])).expect("it fits");
    assert_eq!(
        fitted.dropped,
        [OptionalFact::HealthDetail, OptionalFact::DeferralDetail]
    );
    let mut kept = required("x", pad);
    kept.observed = observed();
    assert_eq!(fitted.beat, beat(vec![kept]));
    assert_eq!(fitted.beat.encoded_len(), MAX_HEARTBEAT_BYTES);

    // Bytes of the JSON text: escapes and multibyte characters count as what they take.
    let sized = |detail: &str| {
        let mut facts = required("x", 0);
        facts.health_detail = Some(detail.to_owned());
        beat(vec![facts]).encoded_len()
    };
    assert_eq!(sized(&"\"".repeat(10)) - sized(""), 20);
    assert_eq!(sized(&"\u{e9}".repeat(10)) - sized(""), 20);
    assert_eq!(sized(&"a".repeat(10)) - sized(""), 10);

    // Several services: each group goes from every service at once.
    let names: Vec<String> = (0..16).map(|n| format!("s{n}")).collect();
    let many: Vec<ServiceFacts> = names
        .iter()
        .map(|name| with_optional(required(name, 0), MAX_HEARTBEAT_BYTES / 16))
        .collect();
    let fitted = fit(beat(many)).expect("it fits");
    assert_eq!(fitted.dropped, [OptionalFact::HealthDetail]);
    for facts in &fitted.beat.services {
        assert_eq!(facts.health_detail, None);
        assert_eq!(facts.deferred, report());
        assert_eq!(facts.observed, observed());
    }
}

/// Proves the installers count toward the heartbeat's bound as the trusted root does: a
/// heartbeat whose only excess is its installers is refused with the length it has with them,
/// and the same heartbeat with none fits.
///
/// Catches: installers sent on the gRPC route that the bound never measured, so a heartbeat
/// over the coordinator's limit leaves the host.
#[test]
fn installers_count_toward_the_bound() {
    let plain = beat(vec![required("web", 0)]);
    assert_eq!(
        fit(plain.clone()).map(|fitted| fitted.dropped),
        Ok(Vec::new())
    );
    let mut crowded = plain.clone();
    crowded.installers = vec!["i".repeat(MAX_HEARTBEAT_BYTES)];
    let counted = crowded.encoded_len();
    assert_eq!(counted, plain.encoded_len() + MAX_HEARTBEAT_BYTES + 18);
    assert_eq!(fit(crowded), Err(Oversize::Bytes { len: counted }));
}

/// Proves a service's drift counts toward the bound: a drift adds the bytes of its strings, none
/// adds nothing, and a heartbeat whose only excess is a drift is refused with the length it has
/// with it (the drift is not one of the facts dropped to fit).
///
/// Catches: a drift sent on the gRPC route that the bound never measured, so a heartbeat over
/// the coordinator's limit leaves the host.
#[test]
fn a_drift_counts_toward_the_bound() {
    use hostkeeper_link::Drift;
    let plain = beat(vec![required("web", 0)]);
    let mut drifting = plain.clone();
    drifting.services[0].drift = Some(Drift {
        found: Some("2.0".to_owned()),
        recorded: None,
    });
    assert_eq!(
        drifting.encoded_len(),
        plain.encoded_len() + r#","drift":{"found":"2.0","recorded":null}"#.len()
    );
    let mut crowded = plain.clone();
    crowded.services[0].drift = Some(Drift {
        found: Some("f".repeat(MAX_HEARTBEAT_BYTES)),
        recorded: None,
    });
    let counted = crowded.encoded_len();
    assert_eq!(fit(crowded), Err(Oversize::Bytes { len: counted }));
}
