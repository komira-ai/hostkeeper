# =============================================================================
# test_placements_hosts.mojo -- the facts of the alert of a host that refuses its jobs.
# =============================================================================
#
# Ports `the_alert_names_the_provider_down_and_how_long`, `the_alert_names_the_reason_of_the_most_refusals` and
# `a_host_the_coordinator_has_not_heard_raises_nothing` of crates/hostkeeper-coordinator/src/placements_tests.rs. The alert's
# message is step H12's, so these tests assert what it is built from (`RefusingHost`: the host, the reason of the most refusals,
# their number, the providers down, the minutes and the start of the run) where the Rust asserts the text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.testing import LEGACY, beat, id, native, role
from hostkeeper_decide.desired import Desired

from hostkeeper_coordinator_groups.placements import HostRun, Refusing, RefusingHost, refusing_hosts

comptime UNIX: UInt64 = 1_800_000_000


def refusing(reasons: List[String], counts: List[UInt64], down: List[String]) -> Refusing:
    """`mac-1` refusing since 60 s with the refusals `counts` of `reasons`, and the providers `down`."""
    var run = Refusing(60, UNIX + 60)
    run.last_refused = 960
    for i in range(len(reasons)):
        run.refusals.put(reasons[i], counts[i])
    for i in range(len(down)):
        _ = run.down.add(down[i])
    return run^


def heard() raises -> Fleet:
    """A fleet that heard `mac-1`: its daemon's beat, and the node it beat as."""
    var fleet = Fleet(0, QUIET_START)
    fleet.record_in(String(LEGACY), id("mac-1"), role("daemon"), beat("1.0"), 900)
    return native(fleet, SMap[Desired]())


def test_the_alert_names_the_provider_down_and_how_long() raises:
    # Proves: the facts of the alert of a host refusing for provider-down name the provider the job server lists as down, the
    # reason and the refusals in that time, the whole minutes it has taken no job and when the run began; with no provider
    # listed the list is empty; with two, both are named in order.
    # Catches: an alert that drops the reason, the provider or the duration.
    var reasons = List[String]()
    reasons.append("provider-down")
    var counts = List[UInt64]()
    counts.append(840)
    var tier = List[String]()
    tier.append("tierstore")
    var runs = List[HostRun]()
    runs.append(HostRun(id("mac-1"), refusing(reasons, counts, tier)))
    var named = refusing_hosts(heard(), runs, 1020)
    assert_equal(len(named), 1)
    assert_equal(named[0].host, "mac-1")
    assert_equal(named[0].reason, "provider-down")
    assert_equal(named[0].count, 840)
    assert_equal(named[0].minutes, 16)
    assert_equal(named[0].since_unix, UNIX + 60)
    assert_true(named[0].provider_down())
    assert_equal(len(named[0].down), 1)
    assert_equal(named[0].down[0], "tierstore")

    var none = List[String]()
    var unnamed_runs = List[HostRun]()
    unnamed_runs.append(HostRun(id("mac-1"), refusing(reasons, counts, none)))
    var unnamed = refusing_hosts(heard(), unnamed_runs, 1020)
    assert_equal(len(unnamed[0].down), 0)
    assert_true(unnamed[0].provider_down())

    var two = List[String]()
    two.append("lfs")
    two.append("tierstore")
    var three = List[UInt64]()
    three.append(3)
    var two_runs = List[HostRun]()
    two_runs.append(HostRun(id("mac-1"), refusing(reasons, three, two)))
    var both = refusing_hosts(heard(), two_runs, 960)
    assert_equal(len(both[0].down), 2)
    assert_equal(both[0].down[0], "lfs")
    assert_equal(both[0].down[1], "tierstore")


def test_the_alert_names_the_reason_of_the_most_refusals() raises:
    # Proves: of several reasons the facts name the one of the most refusals, the first by name of two with as many; another
    # reason than provider-down is named as the job server spells it and is not a provider down; a minute is counted whole.
    # Catches: an alert naming the reason of the fewest refusals, or the reason given at random between two of as many.
    var reasons = List[String]()
    reasons.append("cpu")
    reasons.append("provider-down")
    var counts = List[UInt64]()
    counts.append(2)
    counts.append(9)
    var none = List[String]()
    var runs = List[HostRun]()
    runs.append(HostRun(id("mac-1"), refusing(reasons, counts, none)))
    var most = refusing_hosts(heard(), runs, 960)
    assert_equal(most[0].reason, "provider-down")
    assert_equal(most[0].count, 9)

    var tied = List[String]()
    tied.append("cpu")
    tied.append("predicted-memory")
    var ones = List[UInt64]()
    ones.append(1)
    ones.append(1)
    var tie_runs = List[HostRun]()
    tie_runs.append(HostRun(id("mac-1"), refusing(tied, ones, none)))
    var tie = refusing_hosts(heard(), tie_runs, 120)
    assert_equal(tie[0].reason, "cpu")
    assert_equal(tie[0].count, 1)
    assert_equal(tie[0].minutes, 1)
    assert_false(tie[0].provider_down())
    # A clock behind the run's start is no minutes at all, not a negative number.
    var early = refusing_hosts(heard(), tie_runs, 30)
    assert_equal(early[0].minutes, 0)


def test_a_host_the_coordinator_has_not_heard_raises_nothing() raises:
    # Proves: a host the coordinator has not heard raises nothing, whatever the job server says of it, while a heard host
    # refusing as long raises its alert; and a host the fleet knows only by a service's beat, with no node, is not heard.
    # Catches: alerts on the job server's other hosts (a cloud pool's), which hostkeeper does not manage, and a filter that
    # drops every host.
    var reasons = List[String]()
    reasons.append("cpu")
    var counts = List[UInt64]()
    counts.append(9)
    var none = List[String]()
    var runs = List[HostRun]()
    runs.append(HostRun(id("ec2-1"), refusing(reasons, counts, none)))
    runs.append(HostRun(id("mac-1"), refusing(reasons, counts, none)))
    var alerts = refusing_hosts(heard(), runs, 960)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].host, "mac-1")
    var beat_only = Fleet(0, QUIET_START)
    beat_only.record_in(String(LEGACY), id("mac-1"), role("daemon"), beat("1.0"), 900)
    var only = List[HostRun]()
    only.append(HostRun(id("mac-1"), refusing(reasons, counts, none)))
    assert_equal(len(refusing_hosts(beat_only, only, 960)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
