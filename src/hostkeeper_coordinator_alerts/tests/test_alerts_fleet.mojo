# =============================================================================
# test_alerts_fleet.mojo -- the words of the alerts `silent_while_updating` and `host_refuses_jobs` (fleet_alerts.mojo), over the facts
# the fleet's `silent_updates` and the groups' `refusing_hosts` answer.
# =============================================================================
#
# Ports the text assertions of crates/hostkeeper-coordinator/src/silent_tests.rs (the_alert_names_the_host_from_the_bound_on, the
# message of both of its cases; the facts themselves are tested by the fleet package's test_silent) and of placements_tests.rs
# (the_alert_names_the_provider_down_and_how_long, the_alert_names_the_reason_of_the_most_refusals; a_host_the_coordinator_has_not_heard_
# raises_nothing is the groups' test_job_server, which tests `refusing_hosts`).
#
# Not ported here: the Rust's whole-coordinator assertions through `derive` and `Alerts.List` (test_alerts_observe.mojo and test_alerts_observe_more.mojo).
#
# New: `test_a_host_never_reported_updating_says_it_was_ordered_and_never_reported`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import AlertSeverity

from hostkeeper_coordinator_fleet.silent import SilentUpdate
from hostkeeper_coordinator_groups.placements import RefusingHost

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.fleet_alerts import host_refuses_jobs, silent_while_updating
from hostkeeper_coordinator_alerts.kind import Kind

comptime UNIX: UInt64 = 1_800_000_000


def _one(updates: List[SilentUpdate]) raises -> Alert:
    var found = silent_while_updating(updates)
    assert_equal(len(found), 1)
    return found[0].copy()


def _silent(target: String, silent: Int, said: Int) -> List[SilentUpdate]:
    var out = List[SilentUpdate]()
    out.append(SilentUpdate("store", "d1", target, silent, said))
    return out^


# Proves: a host silent mid-update is named with the service, the update's target and the whole message; the alert is critical.
# Catches: an alert that names the wrong version, or that drops the advice to check the host.
def test_the_alert_names_the_host_from_the_bound_on() raises:
    var alert = _one(_silent("2.0", 3600, SilentUpdate.REPORTED))
    assert_true(
        alert
        == Alert(
            Subject.of(Kind.SILENT_WHILE_UPDATING, service="store", host="d1", version="2.0"),
            (
                "d1 has not heartbeated for 3600 s and its last word was an update of store to 2.0: after 3600 s of silence that word"
                " holds no update slot and no rollout place, so the other rollouts go on. The update may still be running on the host:"
                " check the host before acting on it"
            ),
            Said(),
        )
    )
    assert_true(alert.subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
    assert_true("for 3660 s and" in _one(_silent("2.0", 3660, SilentUpdate.REPORTED)).message)


# Proves: a host ordered an update that never reported it is told so in its own words, with the same version and silence.
# Catches: the order worded as a last word of the host, which it never gave.
def test_a_host_never_reported_updating_says_it_was_ordered_and_never_reported() raises:
    var alert = _one(_silent("2.0", 3700, SilentUpdate.ORDERED))
    assert_equal(
        alert.message,
        (
            "d1 has not heartbeated for 3700 s and it was ordered an update of store to 2.0 and never reported it: after 3600 s of"
            " silence that word holds no update slot and no rollout place, so the other rollouts go on. The update may still be running"
            " on the host: check the host before acting on it"
        ),
    )
    assert_equal(alert.subject.version, "2.0")
    assert_equal(len(silent_while_updating(List[SilentUpdate]())), 0)


def _refusing(reason: String, count: UInt64, var down: List[String], minutes: Int) -> List[RefusingHost]:
    var out = List[RefusingHost]()
    out.append(RefusingHost("mac-1", reason, count, down^, UNIX + 60, minutes))
    return out^


def _down(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(String(n))
    return out^


def _want(message: String, reason: String) -> Alert:
    var said = Said()
    said.reason = reason.copy()
    said.since_unix = UNIX + 60
    return Alert(Subject.of(Kind.HOST_REFUSES_JOBS, host="mac-1"), message, said^)


# Proves: the alert of a host refusing for provider-down names the provider the job server lists as down, how long it has taken no job
# and the refusals in that time, in plain words, and says when it ends; with no provider listed it says a mount provider is down; with
# two, it names both.
# Catches: an alert text that drops the reason, the provider or the duration.
def test_the_alert_names_the_provider_down_and_how_long() raises:
    var named = host_refuses_jobs(_refusing("provider-down", 840, _down("tierstore"), 16))
    assert_equal(len(named), 1)
    assert_true(
        named[0]
        == _want(
            (
                "mac-1 has taken no job for 16 minutes while jobs wait that it could run: the job server refuses it because the mount"
                " provider tierstore is down on the host (provider-down, 840 refusals in that time). It ends at the host's next"
                " placement"
            ),
            "provider-down",
        )
    )
    var unnamed = host_refuses_jobs(_refusing("provider-down", 840, _down(), 16))
    assert_true(
        unnamed[0]
        == _want(
            (
                "mac-1 has taken no job for 16 minutes while jobs wait that it could run: the job server refuses it because a mount"
                " provider its jobs name is down on the host (provider-down, 840 refusals in that time). It ends at the host's next"
                " placement"
            ),
            "provider-down",
        )
    )
    var two = host_refuses_jobs(_refusing("provider-down", 3, _down("lfs", "tierstore"), 15))
    assert_true("the mount providers lfs, tierstore are down on the host" in two[0].message)


# Proves: the alert names the reason the facts carry, another reason than provider-down as the job server spells it, one minute and one
# refusal singular; a host with no facts gives no alert.
# Catches: a reason worded as provider-down, or a plural for one.
def test_the_alert_names_the_reason_of_the_most_refusals() raises:
    var tie = host_refuses_jobs(_refusing("cpu", 1, _down(), 1))
    assert_true(
        tie[0]
        == _want(
            (
                "mac-1 has taken no job for 1 minute while jobs wait that it could run: the job server refuses it for the reason cpu"
                " (1 refusal in that time). It ends at the host's next placement"
            ),
            "cpu",
        )
    )
    assert_equal(len(host_refuses_jobs(List[RefusingHost]())), 0)
    assert_true(tie[0].subject.kind.severity() == Kind.HOST_REFUSES_JOBS.severity())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
