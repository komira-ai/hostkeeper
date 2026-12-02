//! A halt clears itself when its host serves the desired version (`docs/design/host-updates.md`,
//! section 3.9, `halt_heal`): the coordinator's halt when every report it holds is the host's, and
//! a host's own halt. Every time is the rig's clock.

use hostkeeper_wire::wire::ServiceBeat;

use crate::halt_heal_tests::{answer, entries, generation, halt_of, halting};
use crate::marks_support::{WEB, rig, runs, set};
use crate::testutil::Rig;

/// The reason of a clear of a halt whose host serves 0.3.225.
const SERVES: &str = "the host serves the desired version 0.3.225";

/// A rig whose `d1` halted its update of `WEB` to 0.3.225, the version desired.
async fn halted_at_desired(name: &str) -> Rig {
    let rig = rig(name, "");
    set(&rig, WEB, "0.3.225", 8).await;
    answer(&rig, "d1", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
    assert_eq!(
        halt_of(&rig).map(|halt| halt.node_id),
        Some("d1".to_owned())
    );
    rig
}

/// `WEB` as a host reports it running `running`, in `health`, its last update a success at
/// `running`: the update or the force that reached it.
fn serving(running: &str, health: &str) -> ServiceBeat {
    serving_after(
        running,
        health,
        serde_json::json!({"target": running, "outcome": "succeeded"}),
    )
}

/// `WEB` as a host reports it running `running`, in `health`, with `last_update` as its last
/// update.
fn serving_after(running: &str, health: &str, last_update: serde_json::Value) -> ServiceBeat {
    let mut one = runs(WEB, running);
    one.health = serde_json::from_value(serde_json::json!(health)).expect("a health");
    one.last_update = serde_json::from_value(last_update).expect("an update");
    one
}

/// Proves: a halt whose every report is from one host is cleared by that host's heartbeat that
/// reports, outside an update, the desired version running and healthy, its last update a success
/// at that version: one `clear_halt` by the coordinator naming the host with the reason that says
/// why, and the generation counts; a host that is unhealthy, or runs another version, leaves it
/// standing.
///
/// Catches: a halt that holds a host that is serving the desired version, or one cleared by a
/// host that is not.
#[tokio::test]
async fn a_halt_clears_when_its_host_serves_the_desired_version() {
    let rig = halted_at_desired("served-clears").await;
    for beat in [
        serving("0.3.225", "unhealthy"),
        serving("0.3.224", "healthy"),
    ] {
        answer(&rig, "d1", vec![beat]);
        assert!(halt_of(&rig).is_some());
    }
    assert!(entries(&rig, "clear_halt").is_empty());

    answer(&rig, "d1", vec![serving("0.3.225", "healthy")]);
    assert_eq!(halt_of(&rig), None);
    assert_eq!(generation(&rig), 1);
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 1);
    assert_eq!(cleared[0].by, "coordinator");
    assert_eq!(cleared[0].service.as_deref(), Some(WEB));
    assert_eq!(cleared[0].node_id.as_deref(), Some("d1"));
    assert_eq!(cleared[0].reason.as_deref(), Some(SERVES));
}

/// Proves: a halt with reports from two hosts is not cleared when one of them serves the desired
/// version, and neither is a halt of one host by another host that serves it.
///
/// Catches: a halt cleared while another host may still be running what it halted.
#[tokio::test]
async fn a_halt_with_reports_of_two_hosts_is_not_cleared_by_one() {
    let rig = halted_at_desired("served-two").await;
    answer(&rig, "d2", vec![halting(WEB, "0.3.223", "0.3.225", None)]);
    answer(&rig, "d1", vec![serving("0.3.225", "healthy")]);
    assert!(halt_of(&rig).is_some());

    let other = halted_at_desired("served-other").await;
    answer(&other, "d2", vec![serving("0.3.225", "healthy")]);
    assert!(halt_of(&other).is_some());
    assert!(entries(&rig, "clear_halt").is_empty());
    assert!(entries(&other, "clear_halt").is_empty());
}

/// Proves: a host that holds a halt of its own and serves the desired version is sent a generation
/// past the one it holds, audited `clear_halt` by the coordinator with the reason, once: a second
/// heartbeat before it has lifted issues no other.
///
/// Catches: a host held by its own halt for a release it already runs, or a generation counted at
/// every heartbeat.
#[tokio::test]
async fn a_host_that_serves_the_desired_version_lifts_its_own_halt() {
    let rig = rig("served-own", "");
    set(&rig, WEB, "0.3.225", 8).await;
    let held = || {
        let mut one = serving("0.3.225", "healthy");
        one.local_halt =
            serde_json::from_value(serde_json::json!({"reason": "not_ready", "generation": 4}))
                .expect("a halt");
        one
    };
    let (told, _) = answer(&rig, "d1", vec![held()]);
    assert_eq!(generation(&rig), 5);
    assert_eq!(told.halts.get(WEB), Some(&5));
    let cleared = entries(&rig, "clear_halt");
    assert_eq!(cleared.len(), 1);
    assert_eq!(cleared[0].by, "coordinator");
    assert_eq!(cleared[0].node_id.as_deref(), Some("d1"));
    assert_eq!(cleared[0].reason.as_deref(), Some(SERVES));

    answer(&rig, "d1", vec![held()]);
    assert_eq!(generation(&rig), 5);
    assert_eq!(entries(&rig, "clear_halt").len(), 1);
}

/// Proves: a halt raised at the desired version in the verify phase after the cutover, whose host
/// still runs that version healthy and whose last update is the failed halt-phase report, stands
/// over several heartbeats, whatever else the last update says that is not a success at the
/// desired version (a success at another target, a failure at the desired one, none): nothing is
/// audited and no generation counts.
///
/// Catches: a halt cleared because the host runs the desired version healthy while the report that
/// raised the halt is its last update, which lets a host back in that an operator is to look at.
#[tokio::test]
async fn a_halt_raised_at_the_desired_version_after_its_cutover_stands() {
    let rig = halted_at_desired("served-cutover").await;
    let failed = serde_json::json!({
        "target": "0.3.225", "outcome": "failed", "phase": "halt", "reason": "not_ready"
    });
    let succeeded_elsewhere = serde_json::json!({"target": "0.3.224", "outcome": "succeeded"});
    for _ in 0..3 {
        for last in [&failed, &succeeded_elsewhere] {
            let one = serving_after("0.3.225", "healthy", last.clone());
            let (_, order) = answer(&rig, "d1", vec![one]);
            assert_eq!(order, None);
            assert!(halt_of(&rig).is_some());
        }
        answer(&rig, "d1", vec![runs(WEB, "0.3.225")]);
        assert!(halt_of(&rig).is_some());
    }
    assert_eq!(generation(&rig), 0);
    assert!(entries(&rig, "clear_halt").is_empty());
}
