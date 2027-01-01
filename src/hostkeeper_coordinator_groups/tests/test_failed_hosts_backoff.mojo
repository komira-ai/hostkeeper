# =============================================================================
# test_failed_hosts_backoff.mojo -- the retry of a failure the host can clear by itself, after the group's `defer_backoff`.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs that order hosts of a group through their heartbeats on the
# manual clock: a_failure_the_host_can_clear_is_ordered_again_after_the_backoff and only_a_failure_the_host_can_clear_is_retried.
#
# The first test is ported in part: its lines that read the `failed_update` alerts are not ported (the step that raises the
# alerts, H12); the orders, the try each is ordered at and the gate's reasons are asserted as the Rust does. The rest of the
# file is ported in this package's test_failed_hosts_plan.mojo, test_failed_hosts_slots.mojo, test_failed_hosts_retry.mojo and
# test_failed_hosts_deferral.mojo, the decide package's test_failed_hosts.mojo and test_failed_ceiling.mojo, and the fleet
# package's test_failure_runs.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import DeferBackoff, FailThreshold
from hostkeeper_wire import Class, Outcome, Phase, ServiceBeat, UpdateResult

from hostkeeper_decide.consts import CLEARS_BY_ITSELF
from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import runs

from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    busy,
    failure,
    invalid,
    one_web,
    order_with,
    retried,
    slot_continue,
    try_of,
    web_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import stages_of, why_in_groups
from hostkeeper_coordinator_groups.testing_host_groups import empty_policy


def _busy_try(order_try: UInt64) raises -> List[ServiceBeat]:
    """A host's beats when it failed 2.0 for `busy` at the try `order_try`."""
    var report = busy()
    report.order_try = Optional[UInt64](order_try)
    return web_failed(report)


# Proves: a failure the host can clear by itself (`busy`) is ordered again by itself once the group's `defer_backoff` has passed
# since the host reported it, and not a second before: 60 s after the first failure, 120 s after the second (`factor` 2), each at the
# try past the failed one; once the host runs the version it is ordered nothing.
# Catches: a host held at `failed_here` for good by a moment of its own (another update running, its package manager busy), which
# only an operator's `Hosts.Retry` lifted; or a retry that does not back off.
def test_a_failure_the_host_can_clear_is_ordered_again_after_the_backoff() raises:
    """A failure the host can clear is ordered again after the backoff."""
    var policy = empty_policy()
    policy.defer_backoff = Optional[DeferBackoff](
        DeferBackoff(Optional[UInt64](UInt64(60)), Optional[UInt32](UInt32(2)), Optional[UInt64](UInt64(600)))
    )
    var hosts = List[String]()
    hosts.append(String("r1"))
    var world = retried(hosts, policy^)
    at(world, 2010)
    assert_equal(try_of(order_with(world, "r1", one_web("1.0"))).value(), 1)
    at(world, 2020)
    assert_false(Bool(order_with(world, "r1", _busy_try(1))))
    at(world, 2079)
    assert_false(Bool(order_with(world, "r1", _busy_try(1))))
    assert_equal(why_in_groups(world, "web", "r1"), "failed_here")
    at(world, 2080)
    assert_equal(try_of(order_with(world, "r1", _busy_try(1))).value(), 2)

    at(world, 2100)
    assert_false(Bool(order_with(world, "r1", _busy_try(2))))
    at(world, 2219)
    assert_false(Bool(order_with(world, "r1", _busy_try(2))))
    at(world, 2220)
    assert_equal(try_of(order_with(world, "r1", _busy_try(2))).value(), 3)

    var done = runs(String("web"), "2.0")
    var last = UpdateResult(version("2.0"), Outcome.SUCCEEDED)
    last.order_try = Optional[UInt64](UInt64(3))
    done.last_update = Optional[UpdateResult](last^)
    var beats = List[ServiceBeat]()
    beats.append(done^)
    at(world, 2230)
    assert_false(Bool(order_with(world, "r1", beats^)))


# Proves: each reason of a failure the host can clear by itself (`busy`, `verify_unavailable`, `fetch_failed`,
# `package_manager_busy`, `no_space`) is ordered again after the group's default `defer_backoff` (300 s), and a failure of a reason
# the host cannot clear (`manifest_invalid`, `digest_mismatch`, `signature`, a missing configuration, the `halted` refusal of a host's
# own halt, and `busy` after the commit) is never ordered again by itself, a day later included: it stays `failed_here` until an
# operator acts.
# Catches: a reason the brief names left out of the retry, or a failure that needs a person (a broken release, a bad signature, a
# host the release cannot set up) ordered again and again.
def test_only_a_failure_the_host_can_clear_is_retried() raises:
    """Only a failure the host can clear is retried."""
    var reasons = List[String]()
    var reports = List[UpdateResult]()
    var again = List[Bool]()
    var clears = CLEARS_BY_ITSELF()
    for i in range(len(clears)):
        reasons.append(clears[i].copy())
        reports.append(failure("2.0", Optional[Phase](), Optional[Class](), clears[i], String()))
        again.append(True)
    reasons.append(String("package_manager_busy_before_commit"))
    reports.append(
        failure(
            "2.0",
            Optional[Phase](Phase.BEFORE_COMMIT),
            Optional[Class](Class.ENVIRONMENT),
            "package_manager_busy",
            String(),
        )
    )
    again.append(True)
    reasons.append(String("manifest_invalid"))
    reports.append(invalid())
    again.append(False)
    reasons.append(String("digest_mismatch"))
    reports.append(failure("2.0", Optional[Phase](), Optional[Class](), "digest_mismatch", String()))
    again.append(False)
    reasons.append(String("signature"))
    reports.append(
        failure(
            "2.0", Optional[Phase](Phase.BEFORE_COMMIT), Optional[Class](Class.ENVIRONMENT), "signature", String()
        )
    )
    again.append(False)
    reasons.append(String("config_missing"))
    reports.append(
        failure(
            "2.0", Optional[Phase](Phase.BEFORE_COMMIT), Optional[Class](Class.ENVIRONMENT), "config_missing", String()
        )
    )
    again.append(False)
    reasons.append(String("halted"))
    reports.append(failure("2.0", Optional[Phase](), Optional[Class](), "halted", String()))
    again.append(False)
    reasons.append(String("busy_after_commit"))
    reports.append(failure("2.0", Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](), "busy", String()))
    again.append(False)

    var hosts = List[String]()
    for i in range(len(reasons)):
        hosts.append(String("h", i + 1))
    var policy = empty_policy()
    policy.stages = stages_of(100)
    policy.rollback_after_failed = Optional[FailThreshold](FailThreshold(Optional[UInt32](UInt32(100)), Optional[UInt32]()))
    var world = retried(hosts, policy^)

    at(world, 2010)
    for i in range(len(hosts)):
        assert_equal(try_of(order_with(world, hosts[i], one_web("1.0"))).value(), 1, reasons[i])
        assert_false(Bool(order_with(world, hosts[i], web_failed(reports[i]))), reasons[i])
    at(world, 2309)
    for i in range(len(hosts)):
        assert_false(Bool(order_with(world, hosts[i], web_failed(reports[i]))), String(reasons[i], " before its backoff"))
    at(world, 2310)
    for i in range(len(hosts)):
        var ordered = try_of(order_with(world, hosts[i], web_failed(reports[i])))
        assert_equal(Bool(ordered), again[i], String(reasons[i], " at its backoff"))
        if again[i]:
            assert_equal(ordered.value(), 2, reasons[i])
    at(world, 2010 + 86400)
    for i in range(len(hosts)):
        if not again[i]:
            assert_false(Bool(order_with(world, hosts[i], web_failed(reports[i]))), String(reasons[i], " a day later"))
            assert_equal(why_in_groups(world, "web", hosts[i]), "failed_here", reasons[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
