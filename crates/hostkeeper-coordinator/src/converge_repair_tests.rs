//! The convergence of a service one of whose hosts is cordoned for repair
//! (docs/design/host-health-alerts.md, section 6): the gate tells such a host no version until an
//! operator puts it back, so the convergence leaves it out of every count, as it does a pair an
//! operator holds.

use std::collections::BTreeSet;

use hostkeeper_wire::wire::{Heartbeat, Outcome};

use crate::converge::{RoleCounts, State};
use crate::fleet::{Fleet, Marks};
use crate::testutil::{LEGACY, beat, converge, desired, fleet, id, last, role, secs, updating};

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

/// Proves: a host cordoned for repair is in no count of the convergence, wherever it stands: live
/// and behind, silent, failed its update to the desired version, or updating; with every other host
/// on the desired version the service is converged, and the counts are those of the other hosts.
///
/// Catches: a host waiting for a hands-on repair keeping every release of the service from
/// converging (in progress as behind, updating or down, or blocked as failed).
#[test]
fn a_host_cordoned_for_repair_is_in_no_count() {
    let d = desired("2.0", 0, 0);
    let others = RoleCounts {
        role: "daemon".to_owned(),
        at_desired: 2,
        updating: 0,
        failed: 0,
        down: 0,
    };
    for (case, third, heard) in [
        ("behind", beat("1.0"), NOW),
        ("silent", beat("1.0"), NOW - 100),
        ("failed", last(beat("1.0"), "2.0", Outcome::Failed), NOW),
        ("updating", updating(beat("1.0"), "2.0"), NOW),
    ] {
        let c = converge(Some(&d), &with_d3_cordoned(third, heard), secs(NOW));
        assert_eq!(c.state, State::Converged, "{case}");
        assert_eq!(c.roles, [others.clone()], "{case}");
    }
}
