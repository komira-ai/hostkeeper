//! The windows and counts of [`Tracker`], on explicit times.

use std::time::Duration;

use hostkeeper_wire::HostId;

use super::{Due, Tracker};
use crate::testutil::id;

fn at(secs: u64) -> Duration {
    Duration::from_secs(secs)
}

/// Looks at `service` of `host` every 30 seconds after `from` and before `to`, as a host that
/// heartbeats does, and asserts that none of them finds a restart due.
fn wait(tracker: &mut Tracker, host: &HostId, (from, to): (u64, u64), after: u64, max: u32) {
    for secs in (from + 30..to).step_by(30) {
        assert_eq!(
            tracker.observe(host, "web", at(secs), after, max),
            Due::Wait,
            "at {secs}"
        );
    }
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
    wait(&mut tracker, &host, (100, 159), 60, 2);
    assert_eq!(tracker.observe(&host, "web", at(159), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(160), 60, 2),
        Due::Restart { secs: 60, nth: 1 }
    );
    tracker.restarted(&host, "web", at(160));
    wait(&mut tracker, &host, (160, 219), 60, 2);
    assert_eq!(tracker.observe(&host, "web", at(219), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(220), 60, 2),
        Due::Restart { secs: 60, nth: 2 }
    );
    tracker.restarted(&host, "web", at(220));
    wait(&mut tracker, &host, (220, 280), 60, 2);
    assert_eq!(
        tracker.observe(&host, "web", at(280), 60, 2),
        Due::Capped { secs: 60 }
    );
    tracker.said_capped(&host, "web");
    wait(&mut tracker, &host, (280, 340), 60, 2);
    assert_eq!(tracker.observe(&host, "web", at(340), 60, 2), Due::Wait);
    wait(&mut tracker, &host, (340, 3_759), 60, 2);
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
    tracker.restarted(&host, "web", at(60));
    tracker.said_capped(&host, "web");
    for secs in [0, 40, 80] {
        tracker.observe(&host, "db", at(secs), 60, 1);
        tracker.observe(&other, "web", at(secs), 60, 1);
    }

    tracker.reset_unlisted(&host, &["db"], at(100));
    // `web` of the host: window and cap said are gone, the restart counts.
    assert_eq!(tracker.observe(&host, "web", at(100), 60, 1), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(130), 60, 1), Due::Wait);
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

/// Proves: a silence of the host of 45 seconds or more between two looks ends the window and the
/// cap said, so the service is unready for a whole window from the look after it; a gap of 44
/// seconds keeps the window; the restarts of the hour are kept through a silence.
///
/// Catches: a window that counts through the time a host was silent, or a cap that is forgotten
/// by one.
#[test]
fn a_silence_of_the_host_ends_the_window_and_keeps_the_restarts_of_the_hour() {
    let (host, mut tracker) = (id("d1"), Tracker::default());
    assert_eq!(tracker.observe(&host, "web", at(0), 60, 2), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(44), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(88), 60, 2),
        Due::Restart { secs: 88, nth: 1 }
    );
    tracker.restarted(&host, "web", at(88));

    // The host is silent from 88 to 133, 45 seconds: the window starts again at 133.
    assert_eq!(tracker.observe(&host, "web", at(133), 60, 2), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(177), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(193), 60, 2),
        Due::Restart { secs: 60, nth: 2 }
    );
    tracker.restarted(&host, "web", at(193));
    assert_eq!(tracker.observe(&host, "web", at(223), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(253), 60, 2),
        Due::Capped { secs: 60 }
    );
    tracker.said_capped(&host, "web");
    assert_eq!(tracker.observe(&host, "web", at(290), 60, 2), Due::Wait);

    // A silence ends the cap said too, and the two restarts of the hour still count.
    assert_eq!(tracker.observe(&host, "web", at(400), 60, 2), Due::Wait);
    assert_eq!(tracker.observe(&host, "web", at(430), 60, 2), Due::Wait);
    assert_eq!(
        tracker.observe(&host, "web", at(460), 60, 2),
        Due::Capped { secs: 60 }
    );
}
