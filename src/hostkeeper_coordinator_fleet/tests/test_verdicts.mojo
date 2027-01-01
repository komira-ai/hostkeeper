# =============================================================================
# test_verdicts.mojo -- the verdicts counted toward an automatic rollback.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/verdicts.rs, which the Rust crate tests through the coordinator's
# rig and the verdicts file (verdict_acks_tests.rs, verdict_file_tests.rs): `observe`, `restore`, `all_of`, `keep_only`,
# `keep_only_of` and `of`. The tests that restart a coordinator over the verdicts file, and those that read the file, are
# the steps' that port the file and the rig (verdict_acks_tests.rs: `a_restart_after_an_ack_does_not_order_the_version_again`
# and the like).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, HostId, Heartbeat, OrderId, Outcome, Phase, UpdateResult

from hostkeeper_coordinator_store.halts import FailureAck

from hostkeeper_decide.testing import beat, id, version

from hostkeeper_coordinator_fleet.verdicts import HostMember, Verdicts


def _failure(order: String, order_try: Optional[UInt64]) raises -> UpdateResult:
    """A failure after the commit of the update to 2.0 of the order `order` (none for an updater that names none)."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.AFTER_COMMIT)
    if len(order.as_bytes()) > 0:
        report.order_id = OrderId.parse(order)
    report.order_try = order_try.copy()
    return report^


def _beat_of(report: UpdateResult) raises -> Heartbeat:
    var b = beat("1.0")
    b.last_update = Optional[UpdateResult](report.copy())
    return b^


struct _Only(HostMember, Copyable, Movable):
    """The hosts of a list."""

    var hosts: List[String]

    def __init__(out self, var hosts: List[String]):
        self.hosts = hosts^

    def covers(self, id: HostId) -> Bool:
        for i in range(len(self.hosts)):
            if self.hosts[i] == id.as_str():
                return True
        return False


# Proves: a verdict is counted once per host, order id and try however often the beat is resent; a new try of the same order,
# another order, and another host are each another verdict.
# Catches: a resent verdict counted again (one host's report rolling the release back), and a retry of the order that is
# swallowed by the first try's verdict.
def test_a_verdict_is_counted_once_per_host_order_and_try() raises:
    """A verdict is counted once per host, order and try."""
    var seen = Verdicts()
    var web = String("web")
    var one = _beat_of(_failure("o-1", Optional[UInt64](1)))
    seen.observe(web, id("d1"), one)
    seen.observe(web, id("d1"), one)
    assert_equal(len(seen.of(web, version("2.0"))), 1)
    seen.observe(web, id("d1"), _beat_of(_failure("o-1", Optional[UInt64](2))))
    assert_equal(len(seen.of(web, version("2.0"))), 2)
    seen.observe(web, id("d1"), _beat_of(_failure("o-2", Optional[UInt64](1))))
    assert_equal(len(seen.of(web, version("2.0"))), 3)
    seen.observe(web, id("d2"), one)
    assert_equal(len(seen.of(web, version("2.0"))), 4)
    assert_equal(len(seen.of("db", version("2.0"))), 0)


# Proves: a verdict from an updater that names no order or try is keyed by its host alone, so the host counts once and its
# latest report stands for it.
# Catches: a host that resends a verdict with no order counted again each time, and the first report standing for the latest.
def test_a_verdict_with_no_order_counts_once_per_host_and_its_latest_stands() raises:
    """A verdict with no order counts once per host and its latest stands."""
    var seen = Verdicts()
    var web = String("web")
    var first = _failure("", Optional[UInt64]())
    seen.observe(web, id("d1"), _beat_of(first))
    var later = _failure("", Optional[UInt64]())
    later.class_ = Optional[Class](Class.RELEASE)
    seen.observe(web, id("d1"), _beat_of(later))
    var counted = seen.of(web, version("2.0"))
    assert_equal(len(counted), 1)
    assert_true(counted[0].report.class_.value() == Class.RELEASE)


# Proves: only a release failure is kept: none of a host that runs the version, a failure before the commit, a success, and
# a beat with no report.
# Catches: a success or an environment failure counted toward a rollback.
def test_only_release_failures_are_kept() raises:
    """Only release failures are kept."""
    var seen = Verdicts()
    var web = String("web")
    var before = _failure("o-1", Optional[UInt64](1))
    before.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    seen.observe(web, id("d1"), _beat_of(before))
    var done = UpdateResult(version("2.0"), Outcome.SUCCEEDED)
    seen.observe(web, id("d1"), _beat_of(done))
    seen.observe(web, id("d1"), beat("1.0"))
    var running = _beat_of(_failure("o-1", Optional[UInt64](1)))
    running.version = version("2.0")
    seen.observe(web, id("d1"), running)
    assert_equal(len(seen.all_of(web)), 0)


# Proves: a verdict counted before a restart is counted by `restore`, listed by `all_of` for its service in the order of the
# nested maps (version, then host, then order, then try), and restoring it again changes nothing.
# Catches: a restored verdict that counts twice, or listed under another service.
def test_a_restored_verdict_is_listed_in_order_and_counted_once() raises:
    """A restored verdict is listed in order and counted once."""
    var seen = Verdicts()
    var web = String("web")
    seen.restore(web, id("d2"), _failure("o-1", Optional[UInt64](1)))
    seen.restore(web, id("d1"), _failure("o-1", Optional[UInt64](1)))
    seen.restore(web, id("d1"), _failure("o-1", Optional[UInt64](1)))
    seen.restore(web, id("d1"), _failure("o-1", Optional[UInt64](10)))
    seen.restore(web, id("d1"), _failure("o-1", Optional[UInt64](9)))
    seen.restore("db", id("d1"), _failure("o-1", Optional[UInt64](1)))
    var counted = seen.all_of(web)
    assert_equal(len(counted), 4)
    assert_equal(counted[0].host.as_str(), "d1")
    assert_equal(counted[0].report.order_try.value(), 1)
    assert_equal(counted[1].report.order_try.value(), 9)
    assert_equal(counted[2].report.order_try.value(), 10)
    assert_equal(counted[3].host.as_str(), "d2")


# Proves: `keep_only` forgets the verdicts about every version but the one it is given, and those an ack acknowledges (the
# same host and the whole report), and keeps a report of the same host that differs; a report made again after is a new
# verdict that counts.
# Catches: an acknowledged verdict that counts again at the next heartbeat (the override rolled back), and an ack that hides a
# different report of its host.
def test_keep_only_forgets_other_versions_and_acknowledged_reports() raises:
    """`keep_only` forgets other versions and acknowledged reports."""
    var seen = Verdicts()
    var web = String("web")
    var kept = _failure("o-1", Optional[UInt64](1))
    var other = _failure("o-2", Optional[UInt64](1))
    var older = _failure("o-3", Optional[UInt64](1))
    older.target = version("1.5")
    seen.restore(web, id("d1"), kept.copy())
    seen.restore(web, id("d2"), other.copy())
    seen.restore(web, id("d3"), older^)
    var acked = List[FailureAck]()
    acked.append(FailureAck(String("d1"), kept.copy()))
    acked.append(FailureAck(String("d2"), _failure("o-9", Optional[UInt64](1))))
    seen.keep_only(web, version("2.0"), acked)
    var counted = seen.all_of(web)
    assert_equal(len(counted), 1)
    assert_equal(counted[0].host.as_str(), "d2")
    assert_equal(len(seen.of(web, version("1.5"))), 0)
    seen.observe(web, id("d1"), _beat_of(kept))
    assert_equal(len(seen.of(web, version("2.0"))), 2)


# Proves: `keep_only_of` leaves the verdicts of the hosts it does not cover as they are, whatever version they are about.
# Catches: a group's pass that forgets the verdicts of hosts of another group.
def test_keep_only_of_leaves_the_hosts_it_does_not_cover() raises:
    """`keep_only_of` leaves the hosts it does not cover."""
    var seen = Verdicts()
    var web = String("web")
    var older = _failure("o-3", Optional[UInt64](1))
    older.target = version("1.5")
    seen.restore(web, id("d1"), older.copy())
    seen.restore(web, id("d2"), older^)
    var covered = List[String]()
    covered.append("d1")
    seen.keep_only_of(web, version("2.0"), List[FailureAck](), _Only(covered^))
    var counted = seen.all_of(web)
    assert_equal(len(counted), 1)
    assert_equal(counted[0].host.as_str(), "d2")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
