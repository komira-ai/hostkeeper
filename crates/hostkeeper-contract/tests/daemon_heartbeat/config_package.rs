//! A configuration package is healthy on the wire (komira-ai/hostkeeper#592).
//!
//! A configuration package runs no unit and names no health URL: it only places files, so there
//! is nothing of it to observe. The coordinator counts a host as serving only when no service of
//! it reports unhealthy, so a heartbeat that listed such a package as unhealthy kept its host out
//! of every maintenance run.
//!
//! The daemon under test is the host's own ([`crate::host`]): it lists the packages installed in
//! its packages directory, observes each through its own observer and maps what it saw to the
//! heartbeat, which it encodes for the JSON route and for the gRPC route. The stand-in
//! ([`crate::stand_in`]) keeps each heartbeat as it came in. What is stood in is the host under
//! the observer: the service manager, the processes and the health URLs are the fakes of
//! `hostkeeper-observe`, and the lookup of the coordinator's name answers `127.0.0.1`
//! ([`crate::resolver`]).
//!
//! Each test beats twice and reads both heartbeats: the first goes over JSON, and the stand-in's
//! reply says `grpc-v1`, so the second goes over gRPC. The two routes carry the same health.

use std::net::{IpAddr, Ipv4Addr};

use hostkeeper_link::BeatOutcome;
use hostkeeper_proto::hostkeeper::agent::v1::ServiceBeat;

use crate::host::{HEALTH_URL, Host};
use crate::pki::{self, Ca};
use crate::resolver::Resolver;
use crate::stand_in::{Advertise, Heard, Route, Said, StandIn};

/// The address the coordinator's name looks up to.
const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);

/// A health URL of a service whose probe nothing answers: the observer's fake client has no
/// answer for it, so the probe is refused. Nothing dials it.
const SILENT_URL: &str = "http://127.0.0.1/silent";

/// The heartbeats a daemon on `host` sends the stand-in when it beats twice: the first over JSON,
/// the second over gRPC.
fn two_beats(host: &Host, ca: &Ca) -> [Heard; 2] {
    let stand_in = StandIn::start(ca, Advertise::Grpc);
    let resolver = Resolver::answering(LOOPBACK);
    let mut daemon = host.start(
        host.config(stand_in.addr().port(), None),
        resolver.bounded(),
    );
    for beat in 1..=2 {
        assert_eq!(daemon.beat(), BeatOutcome::Sent, "beat {beat}");
    }
    let heard = stand_in.heard();
    assert_eq!(
        heard.iter().map(|beat| beat.route).collect::<Vec<_>>(),
        [Route::Json, Route::Grpc]
    );
    <[Heard; 2]>::try_from(heard).expect("two heartbeats")
}

/// The services of a heartbeat that came in over gRPC.
fn grpc_services(heard: &Heard) -> &[ServiceBeat] {
    match &heard.said {
        Said::Grpc(request) => &request.services,
        Said::Json(body) => panic!("a heartbeat over JSON, not gRPC: {body}"),
    }
}

/// The health each service of `heard` says, as `name: health` in name order, in the words of the
/// route it came in over: `healthy` over JSON, `HEALTH_HEALTHY` over gRPC.
fn healths(heard: &Heard) -> Vec<String> {
    let mut said: Vec<String> = match &heard.said {
        Said::Json(body) => body["services"]
            .as_array()
            .expect("the services of the heartbeat")
            .iter()
            .map(|service| {
                format!(
                    "{}: {}",
                    service["name"].as_str().expect("a service name"),
                    service["health"].as_str().expect("a health")
                )
            })
            .collect(),
        Said::Grpc(_) => grpc_services(heard)
            .iter()
            .map(|service| format!("{}: {}", service.name, service.health().as_str_name()))
            .collect(),
    };
    said.sort();
    said
}

/// What [`healths`] gives for `services`, each named with whether it is healthy, in name order.
fn expected(heard: &Heard, services: &[(&str, bool)]) -> Vec<String> {
    services
        .iter()
        .map(|&(name, healthy)| match (&heard.said, healthy) {
            (Said::Json(_), true) => format!("{name}: healthy"),
            (Said::Json(_), false) => format!("{name}: unhealthy"),
            (Said::Grpc(_), true) => format!("{name}: HEALTH_HEALTHY"),
            (Said::Grpc(_), false) => format!("{name}: HEALTH_UNHEALTHY"),
        })
        .collect()
}

/// Proves: a configuration package (no run unit, no health URL) installed beside a service that
/// runs and answers its health URL is carried as healthy over JSON and over gRPC, as the service
/// is, so no service of the host reports unhealthy. Over gRPC the package's reason says
/// `unmonitored`: why nothing of it was observed.
///
/// Catches: a daemon that sends a service with nothing to observe as unhealthy (or unspecified),
/// which keeps the host out of every maintenance run, since the coordinator counts a host as
/// serving only when none of its services is unhealthy.
#[test]
fn a_config_package_is_reported_healthy_beside_a_running_service() {
    let ca = pki::ca();
    let host = Host::enrolled("config-beside-service", &ca);
    host.install("baseline", "1.0.0", &[], None);
    host.install("web", "1.0.0", &["web.service"], Some(HEALTH_URL));
    host.serves("web", "1.0.0", "web.service");

    let [json, grpc] = two_beats(&host, &ca);

    for heard in [&json, &grpc] {
        assert_eq!(
            healths(heard),
            expected(heard, &[("baseline", true), ("web", true)])
        );
    }
    let baseline = grpc_services(&grpc)
        .iter()
        .find(|service| service.name == "baseline")
        .expect("the configuration package is listed");
    assert_eq!(baseline.health_reason.as_deref(), Some("unmonitored"));
}

/// Proves: a host whose installed packages are all configuration packages (a Mac's usual case)
/// sends none of them as unhealthy, over JSON or gRPC: every service of its heartbeats is
/// healthy.
///
/// Catches: the same defect with no running service to carry the host: a daemon that reports a
/// package it cannot observe as unhealthy leaves such a host with nothing but unhealthy services.
#[test]
fn a_host_with_only_config_packages_reports_none_of_them_unhealthy() {
    let ca = pki::ca();
    let host = Host::enrolled("config-only", &ca);
    host.install("baseline", "1.0.0", &[], None);
    host.install("motd", "2.1.0", &[], None);

    let [json, grpc] = two_beats(&host, &ca);

    for heard in [&json, &grpc] {
        assert_eq!(
            healths(heard),
            expected(heard, &[("baseline", true), ("motd", true)])
        );
    }
}

/// Proves: a configuration package being healthy does not hide a service that is not: beside a
/// package that places files, a service whose unit is stopped and a service with no unit whose
/// health URL refuses the probe are both unhealthy over JSON and over gRPC.
///
/// Catches: a daemon that, to make a package with nothing to observe healthy, reports every
/// service that runs no unit as healthy, or every service of a host that has a configuration
/// package.
#[test]
fn a_service_that_is_unhealthy_is_still_reported_unhealthy_beside_a_config_package() {
    let ca = pki::ca();
    let host = Host::enrolled("config-beside-failing", &ca);
    host.install("baseline", "1.0.0", &[], None);
    host.install("web", "1.0.0", &["web.service"], Some(HEALTH_URL));
    host.stops("web.service");
    host.install("probe", "1.0.0", &[], Some(SILENT_URL));

    let [json, grpc] = two_beats(&host, &ca);

    for heard in [&json, &grpc] {
        assert_eq!(
            healths(heard),
            expected(
                heard,
                &[("baseline", true), ("probe", false), ("web", false)]
            )
        );
    }
}
