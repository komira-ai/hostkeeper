//! The daemon keeps heartbeating over the address it last reached the coordinator at when the
//! coordinator's name can no longer be looked up (komira-ai/hostkeeper#615).
//!
//! The daemon under test is the host's own ([`crate::host`]): its heartbeat loop, its
//! coordinator link with the reach of the coordinator's name, and the file in its state directory
//! that keeps the address the coordinator was last reached at. The coordinator is the stand-in
//! ([`crate::stand_in`]), which counts the heartbeats it answered. The one thing replaced is the
//! lookup of the name ([`crate::resolver`]), which answers `127.0.0.1` for the first heartbeats
//! and then fails as `getaddrinfo` does for a name that does not exist, as it does when the
//! resolver cannot answer, or hangs behind the daemon's own bounded lookup.
//!
//! This replaces the lookup only. The same scenario through the system resolver (`getaddrinfo`
//! reading a resolver configuration the test controls) needs a runner that gives the test a user
//! and a mount namespace, to bind a `resolv.conf` of its own over the host's, and waits on one;
//! nothing here reads or writes a file outside the test's scratch directory.
//!
//! Every test beats by hand (`Heartbeater::beat_once`) and judges by progress: the stand-in's
//! count of the heartbeats it answered, and the beats the daemon says it sent. None waits for
//! the heartbeat period, and none asserts how long anything took. A hung lookup is given up on
//! by the daemon's `BackgroundLookup` at [`crate::resolver::HANG_BOUND`]; it never returns
//! before.

use std::fs;
use std::io;
use std::net::{IpAddr, Ipv4Addr};

use hostkeeper_link::{BeatOutcome, LinkError};

use crate::host::{Beating, Host};
use crate::pki::{self, COORDINATOR_NAME, Ca};
use crate::resolver::{Failure, Resolver};
use crate::stand_in::{Advertise, Route, StandIn};

/// The address the name looks up to while it can be looked up, and the address of the stand-in.
const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);

/// The heartbeats sent while the name looks up.
const GOOD_BEATS: usize = 2;

/// The heartbeats sent after the name cannot be looked up.
const FURTHER_BEATS: usize = 3;

/// What becomes of the name.
#[derive(Clone, Copy)]
enum Loss {
    /// The zone says the name does not exist (NXDOMAIN, `EAI_NONAME`).
    NoSuchName,
    /// The resolver cannot answer (SERVFAIL, `EAI_AGAIN`).
    TryAgain,
    /// The lookup does not return.
    Hangs,
}

impl Loss {
    /// From now on, `resolver` loses the name this way.
    fn on(self, resolver: &Resolver) {
        match self {
            Loss::NoSuchName => resolver.fail(Failure::NoSuchName),
            Loss::TryAgain => resolver.fail(Failure::TryAgain),
            Loss::Hangs => resolver.hang(),
        }
    }

    /// The error of the lookup, as the daemon's reach words it in its log: the words of the
    /// failure, or the daemon's own `BackgroundLookup`'s for a lookup it gave up waiting for.
    fn why(self) -> &'static str {
        match self {
            Loss::NoSuchName => Failure::NoSuchName.text(),
            Loss::TryAgain => Failure::TryAgain.text(),
            Loss::Hangs => "the lookup is still running",
        }
    }
}

/// An enrolled host that carries one installed package, which its heartbeats list.
fn carrying_host(name: &str, ca: &Ca) -> Host {
    let host = Host::enrolled(name, ca);
    host.install("baseline", "1.0.0", &[], None);
    host
}

/// The text of the address file that keeps the stand-in's address.
fn kept(port: u16) -> String {
    format!(r#"{{"name":"{COORDINATOR_NAME}","address":"127.0.0.1:{port}"}}"#)
}

/// The line the daemon logs when it reaches the coordinator at the address it remembers because
/// the name cannot be looked up.
fn remembered_line(port: u16, why: &str) -> String {
    format!(
        "the coordinator {COORDINATOR_NAME} answers at 127.0.0.1:{port}, the last address that \
         answered as it (its name cannot be looked up: {why})"
    )
}

/// The line the daemon logs when it reaches the coordinator at the config's `coordinator_ip`
/// because the name cannot be looked up.
fn configured_line(port: u16, why: &str) -> String {
    format!(
        "the coordinator {COORDINATOR_NAME} answers at 127.0.0.1:{port}, the daemon config's \
         coordinator_ip (its name cannot be looked up: {why})"
    )
}

/// The lines of the daemon's log that say where the coordinator was reached.
fn reach_lines(daemon: &Beating) -> Vec<String> {
    daemon
        .lines()
        .into_iter()
        .filter(|line| line.starts_with("the coordinator"))
        .collect()
}

/// The lines of the daemon's log that say a heartbeat was not sent.
fn error_lines(daemon: &Beating) -> Vec<String> {
    daemon
        .lines()
        .into_iter()
        .filter(|line| line.starts_with("error: "))
        .collect()
}

/// The routes of `beats` heartbeats: the first over JSON, and the rest over gRPC when the
/// stand-in's replies say it serves it.
fn routes(advertise: Advertise, beats: usize) -> Vec<Route> {
    (0..beats)
        .map(|beat| match (advertise, beat) {
            (Advertise::Grpc, 1..) => Route::Grpc,
            _ => Route::Json,
        })
        .collect()
}

/// The scenario of the incident: a daemon that has heartbeated through the coordinator's name,
/// whose name then cannot be looked up as `loss` says, beats [`FURTHER_BEATS`] more times, and the
/// stand-in answers each: the count of heartbeats it answered keeps rising, each came in on the
/// route the replies chose, and the address file and the log say the address they went to is the
/// one the coordinator was last reached at.
fn keeps_beating(name: &str, loss: Loss, advertise: Advertise) {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, advertise);
    let port = stand_in.addr().port();
    let host = carrying_host(name, &ca);
    let resolver = Resolver::answering(LOOPBACK);
    let mut daemon = host.start(host.config(port, None), resolver.bounded());

    for beat in 1..=GOOD_BEATS {
        assert_eq!(
            daemon.beat(),
            BeatOutcome::Sent,
            "beat {beat}, while the name looks up"
        );
        assert_eq!(stand_in.heard().len(), beat);
    }
    assert_eq!(
        fs::read_to_string(host.address_file()).expect("the kept address"),
        kept(port),
        "the address the coordinator answered at is kept"
    );
    assert_eq!(reach_lines(&daemon), Vec::<String>::new());

    let asked_before = resolver.asked().len();
    loss.on(&resolver);
    let total = GOOD_BEATS + FURTHER_BEATS;
    for beat in GOOD_BEATS + 1..=total {
        assert_eq!(
            daemon.beat(),
            BeatOutcome::Sent,
            "beat {beat}, with the name lost"
        );
        assert_eq!(
            stand_in.heard().len(),
            beat,
            "the stand-in answered beat {beat}"
        );
    }

    let heard = stand_in.heard();
    assert_eq!(
        heard.iter().map(|beat| beat.route).collect::<Vec<_>>(),
        routes(advertise, total)
    );
    assert!(
        heard.iter().all(|beat| beat.dialed == stand_in.addr()),
        "every heartbeat came in at the stand-in's address"
    );
    let asked = resolver.asked();
    assert!(
        asked.len() > GOOD_BEATS,
        "the name was looked up again after it was lost: {asked:?}"
    );
    if let Loss::Hangs = loss {
        assert_eq!(
            asked.len(),
            asked_before + 1,
            "one lookup was started after the resolver hung, and every later beat waited for it \
             instead of starting another: {asked:?}"
        );
    }
    assert!(
        asked
            .iter()
            .all(|(name, at)| name == COORDINATOR_NAME && *at == port),
        "only the coordinator's name was looked up: {asked:?}"
    );
    assert_eq!(
        fs::read_to_string(host.address_file()).expect("the kept address"),
        kept(port)
    );
    assert_eq!(
        reach_lines(&daemon),
        [remembered_line(port, loss.why())],
        "the daemon says once that it reaches the coordinator at the address it remembers"
    );
}

/// Proves: a daemon whose coordinator's name stops existing (NXDOMAIN) after its first
/// heartbeats goes on heartbeating over the JSON route: each further beat is answered by the
/// stand-in, which counts one more heartbeat each time, at the address the coordinator was last
/// reached at, which the state directory keeps and the daemon's log names.
///
/// Catches: a daemon that looks the name up for every heartbeat and sends nothing when the
/// lookup fails, which counts the host down after 45 seconds while the coordinator is up.
#[test]
fn heartbeats_keep_arriving_over_json_when_the_name_does_not_exist() {
    keeps_beating("loss-nx-json", Loss::NoSuchName, Advertise::JsonOnly);
}

/// Proves: as the beats over JSON do, over gRPC: the first beat goes over JSON, the reply says
/// `grpc-v1`, and every beat after it, with the name gone, is a gRPC call the stand-in answers
/// at the remembered address.
///
/// Catches: a gRPC link that looks the name up on its own and sends nothing when it fails, or
/// one that falls back to the JSON route instead of dialing the remembered address.
#[test]
fn heartbeats_keep_arriving_over_grpc_when_the_name_does_not_exist() {
    keeps_beating("loss-nx-grpc", Loss::NoSuchName, Advertise::Grpc);
}

/// Proves: a resolver that cannot answer (SERVFAIL, an upstream that is down) leaves the
/// heartbeats over JSON as a name that does not exist does: each further beat is answered at the
/// remembered address.
///
/// Catches: a daemon that treats only one kind of failure of the lookup as a reason to dial
/// the address it remembers.
#[test]
fn heartbeats_keep_arriving_over_json_when_the_resolver_cannot_answer() {
    keeps_beating("loss-again-json", Loss::TryAgain, Advertise::JsonOnly);
}

/// Proves: a resolver that cannot answer leaves the heartbeats over gRPC as it does over JSON.
///
/// Catches: a gRPC link that dials the remembered address only after one kind of failure.
#[test]
fn heartbeats_keep_arriving_over_grpc_when_the_resolver_cannot_answer() {
    keeps_beating("loss-again-grpc", Loss::TryAgain, Advertise::Grpc);
}

/// Proves: a lookup that never returns does not hold the heartbeat: the daemon's own bounded
/// lookup gives up on it, and the beat is sent over JSON to the remembered address, each further
/// beat the same, with the one lookup still running behind them.
///
/// Catches: a heartbeat that waits for the lookup for as long as the resolver takes (tens of
/// seconds when its upstream is gone), or that is not sent when the lookup is not done.
#[test]
fn heartbeats_keep_arriving_over_json_when_the_resolver_hangs() {
    keeps_beating("loss-hang-json", Loss::Hangs, Advertise::JsonOnly);
}

/// Proves: a lookup that never returns does not hold the heartbeats over gRPC either.
///
/// Catches: a gRPC link whose lookup is outside the bound of its call.
#[test]
fn heartbeats_keep_arriving_over_grpc_when_the_resolver_hangs() {
    keeps_beating("loss-hang-grpc", Loss::Hangs, Advertise::Grpc);
}

/// A daemon that reached the coordinator, and is started again while the name is `loss`: its
/// first heartbeat reaches the stand-in at the address the earlier daemon kept in the state
/// directory, and so does each after it.
fn restarts_into(name: &str, loss: Loss) {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, Advertise::JsonOnly);
    let port = stand_in.addr().port();
    let host = carrying_host(name, &ca);
    let config = host.config(port, None);

    let looks_up = Resolver::answering(LOOPBACK);
    let mut first = host.start(config.clone(), looks_up.bounded());
    assert_eq!(first.beat(), BeatOutcome::Sent);
    assert_eq!(stand_in.heard().len(), 1);
    drop(first);
    assert_eq!(
        fs::read_to_string(host.address_file()).expect("the kept address"),
        kept(port)
    );

    let lost = Resolver::answering(LOOPBACK);
    loss.on(&lost);
    let mut restarted = host.start(config, lost.bounded());
    for beat in 2..=3 {
        assert_eq!(
            restarted.beat(),
            BeatOutcome::Sent,
            "beat {beat}, of the daemon started with the name lost"
        );
        assert_eq!(stand_in.heard().len(), beat);
    }
    assert!(
        stand_in
            .heard()
            .iter()
            .all(|beat| beat.dialed == stand_in.addr() && beat.route == Route::Json)
    );
    assert!(
        !lost.asked().is_empty(),
        "the restarted daemon tried the name first"
    );
    assert_eq!(
        fs::read_to_string(host.address_file()).expect("the kept address"),
        kept(port),
        "the kept address is as the earlier daemon left it"
    );
    assert_eq!(reach_lines(&restarted), [remembered_line(port, loss.why())]);
}

/// Proves: a daemon restarted while its coordinator's name does not exist (an update of
/// hostkeeper itself, a reboot with the uplink down) reaches the coordinator at the address the
/// daemon before it kept in its state directory: the stand-in answers the restarted daemon's
/// first heartbeat and each after it.
///
/// Catches: an address that is remembered in memory only, so that a restart while the name
/// cannot be looked up leaves the host silent until the lookup works again.
#[test]
fn a_restarted_daemon_reaches_the_kept_address_when_the_name_does_not_exist() {
    restarts_into("restart-nx", Loss::NoSuchName);
}

/// Proves: a daemon restarted while its resolver hangs reaches the coordinator at the kept
/// address too, the lookup given up on by the daemon's own bound.
///
/// Catches: a start that waits for the lookup before it reads the kept address, or sends
/// nothing while the lookup is running.
#[test]
fn a_restarted_daemon_reaches_the_kept_address_when_the_resolver_hangs() {
    restarts_into("restart-hang", Loss::Hangs);
}

/// Proves: a daemon that never reached the coordinator, with no `coordinator_ip` in its config and
/// a name that does not exist, sends nothing and says so: its beat is `NotSent` with the
/// lookup's error kind, the stand-in hears nothing, no address is kept, and the one line logged
/// of the beat is the error.
///
/// Catches: a daemon that invents an address to send to, keeps one it never reached, or fails
/// without a word.
#[test]
fn a_daemon_that_never_reached_the_coordinator_sends_nothing_when_the_name_does_not_exist() {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, Advertise::JsonOnly);
    let host = carrying_host("never-nx", &ca);
    let resolver = Resolver::answering(LOOPBACK);
    resolver.fail(Failure::NoSuchName);
    let mut daemon = host.start(
        host.config(stand_in.addr().port(), None),
        resolver.bounded(),
    );

    let error = LinkError::Transport(io::ErrorKind::Other);
    assert_eq!(daemon.beat(), BeatOutcome::NotSent(error.clone()));
    assert_eq!(stand_in.heard().len(), 0);
    assert!(!host.address_file().exists(), "no address was reached");
    assert_eq!(error_lines(&daemon), [format!("error: {error}")]);
    assert_eq!(reach_lines(&daemon), Vec::<String>::new());
}

/// Proves: a daemon that never reached the coordinator and whose resolver hangs sends nothing
/// either, its beat given up on at the lookup's bound as `NotSent` of a time-out.
///
/// Catches: a beat that never returns when the lookup does not and the daemon has no address.
#[test]
fn a_daemon_that_never_reached_the_coordinator_sends_nothing_when_the_resolver_hangs() {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, Advertise::JsonOnly);
    let host = carrying_host("never-hang", &ca);
    let resolver = Resolver::answering(LOOPBACK);
    resolver.hang();
    let mut daemon = host.start(
        host.config(stand_in.addr().port(), None),
        resolver.bounded(),
    );

    let error = LinkError::Transport(io::ErrorKind::TimedOut);
    assert_eq!(daemon.beat(), BeatOutcome::NotSent(error.clone()));
    assert_eq!(stand_in.heard().len(), 0);
    assert!(!host.address_file().exists(), "no address was reached");
    assert_eq!(error_lines(&daemon), [format!("error: {error}")]);
}

/// Proves: a daemon whose config names a `coordinator_ip` reaches the coordinator at it when its
/// name has never been looked up: the stand-in answers the first heartbeat and the next, the
/// address is kept, and the daemon's log says it is the config's.
///
/// Catches: a `coordinator_ip` that is read and not dialed, or dialed only after a first
/// success through the name.
#[test]
fn a_daemon_with_coordinator_ip_reaches_the_coordinator_when_the_name_does_not_exist() {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, Advertise::JsonOnly);
    let port = stand_in.addr().port();
    let host = carrying_host("configured-nx", &ca);
    let resolver = Resolver::answering(LOOPBACK);
    resolver.fail(Failure::NoSuchName);
    let mut daemon = host.start(host.config(port, Some(LOOPBACK)), resolver.bounded());

    for beat in 1..=2 {
        assert_eq!(daemon.beat(), BeatOutcome::Sent, "beat {beat}");
        assert_eq!(stand_in.heard().len(), beat);
    }
    assert_eq!(
        fs::read_to_string(host.address_file()).expect("the kept address"),
        kept(port)
    );
    assert_eq!(
        reach_lines(&daemon),
        [configured_line(port, Failure::NoSuchName.text())]
    );
}
