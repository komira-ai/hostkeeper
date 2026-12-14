//! The convergence of a service one of whose hosts is cordoned for repair
//! (docs/design/host-health-alerts.md, section 6): the gate tells such a host no version until an
//! operator puts it back, so the convergence leaves it out of every count, as it does a pair an
//! operator holds, and names it (`in_repair`).

use std::collections::BTreeSet;
use std::time::Duration;

use hostkeeper_wire::wire::{Heartbeat, Outcome};
use serde_json::json;

use crate::converge::{RoleCounts, State};
use crate::fleet::{Fleet, Marks};
use crate::grpc::report::convergence as answered;
use crate::services::ServiceDef;
use crate::testutil::{
    LEGACY, beat, converge, converge_service, desired, fleet, id, last, role, secs, updating,
};

const NOW: u64 = 1_000;

/// The marks of a fleet in which a repair run cordons each host of `hosts`, as
/// [`crate::holds::marks_of`] makes them: cordoned, and so in maintenance too.
fn cordoning(hosts: &[&str]) -> Marks {
    let cordoned: BTreeSet<_> = hosts.iter().copied().map(id).collect();
    Marks {
        in_maintenance: cordoned.clone(),
        cordoned_for_repair: cordoned,
        ..Marks::default()
    }
}

/// The daemons d1 and d2 heard now running 2.0, and d3 heard at `heard` saying `third`, with d3
/// cordoned for repair.
fn with_d3_cordoned(third: Heartbeat, heard: u64) -> Fleet {
    let mut f = fleet(
        secs(NOW),
        &[
            ("d1", role("daemon"), beat("2.0")),
            ("d2", role("daemon"), beat("2.0")),
        ],
    );
    f.record_in(LEGACY, id("d3"), role("daemon"), third, secs(heard));
    f.set_marks(cordoning(&["d3"]));
    f
}

/// The counts of the daemons: `at_desired` at the version and `updating` updating, none failed
/// or down.
fn daemons(at_desired: usize, updating: usize) -> RoleCounts {
    RoleCounts {
        role: "daemon".to_owned(),
        at_desired,
        updating,
        failed: 0,
        down: 0,
    }
}

/// Proves: a host cordoned for repair is in no count of the convergence, wherever it stands: live
/// and behind, silent, failed its update to the desired version, or updating; with every other host
/// on the desired version the service is converged, the counts are those of the other hosts, and
/// the convergence names the cordoned host in `in_repair`.
///
/// Catches: a host waiting for a hands-on repair keeping every release of the service from
/// converging (in progress as behind, updating or down, or blocked as failed), and a converged
/// answer that does not say a host has not got the version.
#[test]
fn a_host_cordoned_for_repair_is_in_no_count() {
    let d = desired("2.0", 0, 0);
    for (case, third, heard) in [
        ("behind", beat("1.0"), NOW),
        ("silent", beat("1.0"), NOW - 100),
        ("failed", last(beat("1.0"), "2.0", Outcome::Failed), NOW),
        ("updating", updating(beat("1.0"), "2.0"), NOW),
    ] {
        let c = converge(Some(&d), &with_d3_cordoned(third, heard), secs(NOW));
        assert_eq!(c.state, State::Converged, "{case}");
        assert_eq!(c.roles, [daemons(2, 0)], "{case}");
        assert_eq!(c.in_repair, ["d3"], "{case}");
    }
}

/// Proves: a host put back (its repair cordon ended) is counted again at once: behind, it keeps
/// the service in progress, updating it is counted updating, and once on the desired version the
/// service is converged again with it counted; it is named in repair no longer.
///
/// Catches: a put-back host left out of the counts, so the service reads converged while it is
/// still behind.
#[test]
fn a_host_put_back_is_counted_again_until_it_reaches_the_version() {
    let d = desired("2.0", 0, 0);
    let mut f = with_d3_cordoned(beat("1.0"), NOW);
    assert_eq!(converge(Some(&d), &f, secs(NOW)).state, State::Converged);

    f.set_marks(Marks::default());
    let behind = converge(Some(&d), &f, secs(NOW));
    assert_eq!(behind.state, State::InProgress);
    assert!(behind.in_repair.is_empty());

    f.record_in(
        LEGACY,
        id("d3"),
        role("daemon"),
        updating(beat("1.0"), "2.0"),
        secs(NOW),
    );
    let moving = converge(Some(&d), &f, secs(NOW));
    assert_eq!(moving.state, State::InProgress);
    assert_eq!(moving.roles, [daemons(2, 1)]);

    f.record_in(LEGACY, id("d3"), role("daemon"), beat("2.0"), secs(NOW));
    let done = converge(Some(&d), &f, secs(NOW));
    assert_eq!(done.state, State::Converged);
    assert_eq!(done.roles, [daemons(3, 0)]);
}

/// Proves: a service every host of which is cordoned for repair has no counted host and is not
/// converged, even with each of them on the desired version: in progress, no role counted, every
/// host named in repair.
///
/// Catches: a service read converged with not one host counted, because every one is out for
/// repair.
#[test]
fn a_service_every_host_of_which_is_cordoned_is_never_converged() {
    let d = desired("2.0", 0, 0);
    let mut f = fleet(
        secs(NOW),
        &[
            ("d1", role("daemon"), beat("2.0")),
            ("d2", role("daemon"), beat("2.0")),
        ],
    );
    f.set_marks(cordoning(&["d1", "d2"]));
    let c = converge(Some(&d), &f, secs(NOW));
    assert_eq!(c.state, State::InProgress);
    assert!(c.roles.is_empty());
    assert_eq!(c.in_repair, ["d1", "d2"]);
}

/// Proves: the convergence names in repair only the hosts the service is assigned to, and none
/// before a desired version is set: a cordoned host of a role the definition does not name is in
/// no count and not named, and the service converges on its builder.
///
/// Catches: a host of another service, or of no role of this one, named in its convergence.
#[test]
fn only_hosts_assigned_the_service_are_named_in_repair() {
    let def = ServiceDef::new("pool", &["builder"]);
    let mut f = Fleet::new(Duration::ZERO, crate::fleet::QUIET_START);
    f.record_named_in("pool", id("b1"), "builder", beat("2.0"), secs(990));
    f.record_named_in("pool", id("x1"), "stranger", beat("1.0"), secs(990));
    f.set_marks(cordoning(&["x1"]));
    let c = converge_service(&def, Some(&desired("2.0", 0, 0)), &f, secs(NOW));
    assert_eq!(c.state, State::Converged);
    assert!(c.in_repair.is_empty());

    f.set_marks(cordoning(&["b1"]));
    let unset = converge_service(&def, None, &f, secs(NOW));
    assert_eq!(unset.state, State::InProgress);
    assert!(unset.in_repair.is_empty());
}

/// Proves: the hosts in repair are in both answers of the convergence: the JSON of
/// `GET /v1/convergence` (`in_repair`) and `Releases.Converge`'s message (`in_repair`, field 11);
/// with none, the JSON has no such key, as before the field, and the message's list is empty.
///
/// Catches: a convergence that names the hosts in repair and an answer that drops them, and a
/// JSON answer whose shape changed for a farm with no host in repair.
#[test]
fn the_hosts_in_repair_are_in_the_json_and_in_the_message() {
    let d = desired("2.0", 0, 0);
    let c = converge(Some(&d), &with_d3_cordoned(beat("1.0"), NOW), secs(NOW));
    let written = serde_json::to_value(&c).expect("JSON");
    assert_eq!(written["in_repair"], json!(["d3"]));
    assert_eq!(answered(&c).in_repair, ["d3"]);

    let alone = fleet(secs(NOW), &[("d1", role("daemon"), beat("2.0"))]);
    let none = converge(Some(&d), &alone, secs(NOW));
    let written = serde_json::to_value(&none).expect("JSON");
    assert_eq!(written.get("in_repair"), None);
    assert!(answered(&none).in_repair.is_empty());
}
