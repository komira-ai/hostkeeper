//! The windows and counts of [`Tracker`], on explicit times.

use std::time::Duration;

use super::{Due, Tracker, is_verdict, order_id};
use crate::testutil::id;

fn at(secs: u64) -> Duration {
    Duration::from_secs(secs)
}

/// Proves: a window is over `after` seconds after the first heartbeat that saw the service
/// unready; a restart starts it again and counts toward the hour; with the hour's restarts used
/// up the cap is due once, and a restart is due again once the oldest is an hour old.
///
/// Catches: a window or a count that is off by one, or a cap that is due at every heartbeat.
#[test]
fn a_window_is_over_after_the_seconds_given_and_the_hour_is_counted() {
    let (host, mut tracker) = (id("d1"), Tracker::default());
    assert_eq!(tracker.observe(&host, "web", at(100), 60, 2), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(159), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(160), 60, 2),
        Due::Restart { secs: 60, nth: 1 }
    );
    tracker.restarted(&host, "web", at(160), order_id(1));
    assert_eq!(tracker.observe(&host, "web", at(219), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(220), 60, 2),
        Due::Restart { secs: 60, nth: 2 }
    );
    tracker.restarted(&host, "web", at(220), order_id(2));
    assert_eq!(
        tracker.observe(&host, "web", at(280), 60, 2),
        Due::Capped { secs: 60 }
    );
    tracker.said_capped(&host, "web");
    assert_eq!(tracker.observe(&host, "web", at(340), 60, 2), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(3_759), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(3_760), 60, 2),
        Due::Restart {
            secs: 3_540,
            nth: 2
        }
    );
}

/// Proves: a reset ends the window and the cap said but keeps the restarts of the last hour,
/// drops the entry when none is left, and `reset_unlisted` resets exactly the services of the
/// host that its heartbeat does not list.
///
/// Catches: a healthy heartbeat that forgets the restarts the cap counts, or one that leaves a
/// window open.
#[test]
fn a_reset_keeps_the_restarts_of_the_hour_and_nothing_else() {
    let (host, other, mut tracker) = (id("d1"), id("d2"), Tracker::default());
    tracker.observe(&host, "web", at(0), 60, 1);
    tracker.restarted(&host, "web", at(60), order_id(1));
    tracker.said_capped(&host, "web");
    tracker.observe(&host, "db", at(0), 60, 1);
    tracker.observe(&other, "web", at(0), 60, 1);

    tracker.reset_unlisted(&host, &["db"], at(100));
    // `web` of the host: window and cap said are gone, the restart counts.
    assert_eq!(tracker.observe(&host, "web", at(100), 60, 1), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(160), 60, 1),
        Due::Capped { secs: 60 }
    );
    // `db` of the host and `web` of the other host are as they were: windows from 0.
    assert_eq!(
        tracker.observe(&host, "db", at(100), 60, 1),
        Due::Restart { secs: 100, nth: 1 }
    );
    assert_eq!(
        tracker.observe(&other, "web", at(100), 60, 1),
        Due::Restart { secs: 100, nth: 1 }
    );

    // Reset an hour on: no restart is left, so nothing is kept.
    tracker.reset(&host, "web", at(4_000));
    assert_eq!(tracker.observe(&host, "web", at(4_000), 60, 1), Due::Wait);
    tracker.reset(&host, "web", at(4_001));
    tracker.reset(&host, "web", at(4_002));
}

/// Proves: only `readiness-restart-` and a number is the order id of a readiness restart, and a
/// queued restart is taken once, for its host.
///
/// Catches: a prefix match that takes the verdict of another order for a restart's.
#[test]
fn the_order_id_of_a_restart_is_told_from_others_and_a_queued_one_is_taken_once() {
    use hostkeeper_wire::wire::{OrderId, Outcome, UpdateResult};
    let verdict = |text: &str| {
        let mut report = UpdateResult::new(
            hostkeeper_wire::version::Version::parse("1.0").expect("a version"),
            Outcome::Succeeded,
        );
        report.order_id = OrderId::parse(text);
        report
    };
    assert!(is_verdict(&verdict(&order_id(42))));
    for text in [
        "readiness-restart-",
        "readiness-restart-4x",
        "clear-record-4",
    ] {
        assert!(!is_verdict(&verdict(text)), "{text}");
    }
    assert!(!is_verdict(&UpdateResult::new(
        hostkeeper_wire::version::Version::parse("1.0").expect("a version"),
        Outcome::Succeeded
    )));

    let (host, mut tracker) = (id("d1"), Tracker::default());
    assert_eq!(tracker.take(&host), None);
    tracker.restarted(&host, "web", at(0), order_id(7));
    assert!(tracker.is_queued(&host, "web"));
    assert_eq!(tracker.take(&id("d2")), None);
    assert_eq!(
        tracker.take(&host),
        Some(("web".to_owned(), "readiness-restart-7".to_owned()))
    );
    assert_eq!(tracker.take(&host), None);
}
