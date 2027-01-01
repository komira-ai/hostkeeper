# =============================================================================
# test_mac_runs.mojo -- the `runs` ring of a Mac: launchd's counts of a service's jobs turned into the restarts of the last ten
# minutes, sample by sample at the test's Unix seconds, whether each observation is one the state file must be written for, and the
# ring kept in the state file across a restart of the daemon.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_runs.rs, 5 of its 6 tests (the same names). Nothing reads a clock or a host's
# files but a scratch state directory.
#
# Not ported: only_a_mac_counts_runs (`counts_runs` is `hostkeeper_daemon::links`', which comes with the link, step H18).
#
# Where the Mojo differs from the Rust: the ring is `RunsRing` of `health_state` with `record` of `mac_runs` as a function, and its
# maps are lists in the byte order of their keys.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.observe import RunUnitRestarts
from hostkeeper_observe.ports import UnitRestarts
from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_daemon_health.health_state import RunSample, RunsRing
from hostkeeper_daemon_health.mac_runs import MAX_RUN_SAMPLES, RECENT_SECS, record
from hostkeeper_daemon_health.testing_core import on_file
from hostkeeper_daemon_health.testing_mac import NOW, mac_keeper
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime JOB = "dev.hostkeeper.web-main"
comptime OTHER = "dev.hostkeeper.web-standby"


def _unit(label: String, count: UInt32, result: String, exit_status: Optional[Int32]) -> RunUnitRestarts:
    return RunUnitRestarts(label, UnitRestarts(count, result, exit_status))


def _job(count: UInt32) -> List[RunUnitRestarts]:
    """`JOB` alone, at `count`, its last run ended by exit code 1."""
    var out = List[RunUnitRestarts]()
    out.append(_unit(JOB, count, "exit-code", Optional[Int32](Int32(1))))
    return out^


def _samples(ring: RunsRing, service: String, label: String) -> List[RunSample]:
    for s in range(len(ring.services)):
        if ring.services[s].name == service:
            for j in range(len(ring.services[s].jobs)):
                if ring.services[s].jobs[j].name == label:
                    return ring.services[s].jobs[j].samples.copy()
    return List[RunSample]()


def _is(got: List[RunSample], want: String) raises:
    """The samples read as `at:count` pairs, a comma between them, are `want`; the times are the test's `NOW` and a number added."""
    var shown = String()
    for i in range(len(got)):
        if i > 0:
            shown += ","
        shown += String(got[i].at - NOW) + ":" + String(got[i].count)
    assert_equal(shown, want)


# Proves a job's restarts: none at its first observation; each rise since counted; a count that does not change keeps no sample
# (nothing to write); a rise more than ten minutes old dropped, the count at the window's start kept as its base. Catches a Mac's
# crash loop never counted, the whole of launchd's count sent as recent, the state file written at every heartbeat, or an old
# restart counted for good.
def test_a_jobs_rises_in_the_last_ten_minutes_are_its_recent_restarts() raises:
    var ring = RunsRing()
    var first = record(ring, "web", _job(3), NOW)
    assert_equal(first.restarts.value().count, UInt32(3))
    assert_equal(first.restarts.value().recent, UInt32(0))
    assert_true(first.changed)
    var same = record(ring, "web", _job(3), NOW + 60)
    assert_equal(same.restarts.value().recent, UInt32(0))
    assert_false(same.changed)
    var two = record(ring, "web", _job(5), NOW + 120)
    assert_equal(two.restarts.value().count, UInt32(5))
    assert_equal(two.restarts.value().recent, UInt32(2))
    assert_true(two.changed)
    var three = record(ring, "web", _job(8), NOW + 300)
    assert_equal(three.restarts.value().recent, UInt32(5))
    assert_true(three.changed)
    assert_equal(three.restarts.value().last_result, "exit-code")
    assert_equal(three.restarts.value().exit_status.value(), Int32(1))
    _is(_samples(ring, "web", JOB), "0:3,120:5,300:8")

    var late = record(ring, "web", _job(8), NOW + 120 + RECENT_SECS)
    assert_equal(late.restarts.value().recent, UInt32(3))
    assert_false(late.changed)
    _is(_samples(ring, "web", JOB), "120:5,300:8")
    var latest = record(ring, "web", _job(8), NOW + 300 + RECENT_SECS)
    assert_equal(latest.restarts.value().recent, UInt32(0))
    assert_false(latest.changed)


# Proves a count that fell (launchd's count started again by a `bootout` and `bootstrap`, as a deploy does) and a time before the
# last sample's each start the job again, counting none. Catches a deploy's reload counted as a crash, or a clock stepped back
# counting a rise.
def test_a_count_that_fell_or_a_clock_stepped_back_starts_again() raises:
    var ring = RunsRing()
    _ = record(ring, "web", _job(10), NOW)
    var rise = record(ring, "web", _job(14), NOW + 60)
    assert_equal(rise.restarts.value().recent, UInt32(4))
    assert_true(rise.changed)
    var fell = record(ring, "web", _job(0), NOW + 120)
    assert_equal(fell.restarts.value().count, UInt32(0))
    assert_equal(fell.restarts.value().recent, UInt32(0))
    assert_true(fell.changed)
    _is(_samples(ring, "web", JOB), "120:0")
    var again = record(ring, "web", _job(2), NOW + 180)
    assert_equal(again.restarts.value().recent, UInt32(2))
    var stepped = record(ring, "web", _job(3), NOW + 30)
    assert_equal(stepped.restarts.value().recent, UInt32(0))
    assert_true(stepped.changed)
    _is(_samples(ring, "web", JOB), "30:3")


# Proves at most `MAX_RUN_SAMPLES` samples of a job are kept, the oldest dropped first, so a job rising faster than that within the
# window still counts at least that many. Catches a ring that grows without bound in the state file.
def test_a_job_keeps_at_most_its_bound_of_samples() raises:
    var ring = RunsRing()
    var bound = UInt32(MAX_RUN_SAMPLES)
    for count in range(bound + 6):
        _ = record(ring, "web", _job(count), NOW + UInt64(count))
    var kept = _samples(ring, "web", JOB)
    assert_equal(len(kept), MAX_RUN_SAMPLES)
    assert_equal(kept[0].count, UInt32(6))
    var last = record(ring, "web", _job(bound + 5), NOW + 100)
    assert_equal(last.restarts.value().count, bound + 5)
    assert_equal(last.restarts.value().recent, bound - 1)
    assert_false(last.changed)


def _both(main: UInt32, standby: UInt32) -> List[RunUnitRestarts]:
    var out = List[RunUnitRestarts]()
    out.append(_unit(JOB, main, "success", Optional[Int32](Int32(0))))
    out.append(_unit(OTHER, standby, "signal", Optional[Int32]()))
    return out^


# Proves the service's restarts sum its jobs (the first job whose result is not `success` gives the result), a job that leaves the
# run set is forgotten (a write), and a service observed with no counts has no restarts and is forgotten: a write when it was held,
# none when it was not. Catches the restarts of a job no longer run kept, or an unobserved service's old count reported or held for
# good.
def test_jobs_and_services_no_longer_counted_are_forgotten() raises:
    var ring = RunsRing()
    _ = record(ring, "web", _both(1, 4), NOW)
    var sum = record(ring, "web", _both(2, 6), NOW + 60)
    assert_equal(sum.restarts.value().count, UInt32(8))
    assert_equal(sum.restarts.value().recent, UInt32(3))
    assert_equal(sum.restarts.value().last_result, "signal")
    assert_false(Bool(sum.restarts.value().exit_status))
    assert_true(sum.changed)
    var gone = record(ring, "web", _job(2), NOW + 120)
    assert_equal(gone.restarts.value().count, UInt32(2))
    assert_equal(gone.restarts.value().recent, UInt32(1), "the job's rise since its first count stays; the job gone is forgotten")
    assert_true(gone.changed)
    assert_equal(len(_samples(ring, "web", OTHER)), 0)
    var none = record(ring, "web", List[RunUnitRestarts](), NOW + 180)
    assert_false(Bool(none.restarts))
    assert_true(none.changed)
    assert_equal(len(ring.services), 0)
    var again = record(ring, "web", List[RunUnitRestarts](), NOW + 240)
    assert_false(Bool(again.restarts))
    assert_false(again.changed)
    var db = record(ring, "db", _job(1), NOW)
    assert_equal(db.restarts.value().count, UInt32(1))
    assert_true(db.changed)
    assert_equal(len(ring.services), 1)
    assert_equal(ring.services[0].name, "db")


# Proves the keeper holds the ring in its state file: a restart of the daemon (a new keeper over the same directory) counts a rise
# since a count the daemon before it saw, and the file holds each sample kept; a service forgotten leaves the file. Catches a Mac
# daemon in a crash loop of its own never counting its restarts (each new process starting an empty window), or the ring not
# written.
def test_the_ring_survives_a_restart_of_the_daemon() raises:
    var dir = Scratch.new("mac-runs-keeper")
    var first = mac_keeper(dir.path, Optional[String]("boot-1"), NOW - 3600)
    var one = first.runs("hostkeeper", _job(1), NOW)
    assert_equal(one.value().count, UInt32(1))
    assert_equal(one.value().recent, UInt32(0))
    _is(_samples(on_file(dir.path).runs, "hostkeeper", JOB), "0:1")
    _ = first^

    var second = mac_keeper(dir.path, Optional[String]("boot-1"), NOW - 3600)
    var rise = second.runs("hostkeeper", _job(4), NOW + 90)
    assert_equal(rise.value().count, UInt32(4))
    assert_equal(rise.value().recent, UInt32(3))
    assert_equal(len(_samples(on_file(dir.path).runs, "hostkeeper", JOB)), 2)
    assert_false(Bool(second.runs("hostkeeper", List[RunUnitRestarts](), NOW + 120)))
    assert_equal(len(on_file(dir.path).runs.services), 0)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
