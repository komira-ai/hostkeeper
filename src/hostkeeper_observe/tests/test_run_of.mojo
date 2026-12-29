# =============================================================================
# test_run_of.mojo -- the units an observer is given for a service whose manifest runs none (`with_run_of`): the daemon's
# own service, whose job the host's installer places. Against the fakes. The port of crates/hostkeeper-observe/tests/run_of.rs.
# =============================================================================
#
# Ported: a_service_given_units_is_observed_through_them_and_no_other_is,
# a_manifest_that_names_units_wins_and_the_last_units_given_stand. Not ported: none. New in the Mojo port:
# services_given_units_each_keep_their_own.
#
# Changes from the Rust: `with_run_of` returns a copy of the observer that holds the entry (the original is not changed, as
# the Rust consumes it); the observer is built from the rig's fakes by `_observer`, once per use.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import digest_of
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    ObserveOptions,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    VersionView,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, Deadline, ExeStat

comptime JOB = "dev.hostkeeper.hostkeeper"
"""The daemon's own job."""
comptime NAMED = "hostkeeper.service"
"""A unit a package names."""
comptime PID: UInt32 = 300
"""The job's main process."""

comptime _Obs = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the four fakes."""


def _deadline() -> Deadline:
    """The deadline of every round: one second to connect, one to read."""
    return Deadline(UInt64(1000), UInt64(1000))


struct _Rig(Movable):
    """The four fakes of one test."""

    var manager: FakeServiceManager
    var process: FakeProcessProbe
    var health: FakeHealthClient
    var expected: FakeExpectedExe

    def __init__(out self):
        self.manager = FakeServiceManager()
        self.process = FakeProcessProbe()
        self.health = FakeHealthClient()
        self.expected = FakeExpectedExe()

    def observer(self) -> _Obs:
        """An observer over the rig's fakes, given nothing."""
        return _Obs(
            self.manager.copy(), self.process.copy(), self.health.copy(), self.expected.copy(), ObserveOptions()
        )


def _one(a: String) -> List[String]:
    """A list of one text."""
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    """A list of two texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _joined(items: List[String]) -> String:
    """The items as one text, each ended by a bar."""
    var out = String()
    for i in range(len(items)):
        out += items[i] + "|"
    return out^


def _stat() -> ExeStat:
    """The stat of the job's executable."""
    return ExeStat(UInt64(10), Int64(20), Int64(30))


def _input(service: String, run: List[String], url: Optional[String]) -> ServiceInput:
    """`service` at 0.1.134, its manifest running `run` and probing `url`."""
    return ServiceInput(
        service.copy(), Optional[Current](Current(run.copy(), url.copy())), Optional[String]("0.1.134")
    )


# Catches a service whose manifest runs no unit left unmonitored though its units were given, or observed through units
# given for another service: given the daemon's job, `hostkeeper` with no `[units] run` is observed through it exactly as if
# its manifest named it (live, its version confirmed by the job's process, healthy with no health URL), while another service
# with no run unit stays unmonitored and asks the service manager nothing.
def test_a_service_given_units_is_observed_through_them_and_no_other_is() raises:
    var rig = _Rig()
    rig.manager.set(JOB, ActiveState.ACTIVE, Optional[UInt32](PID))
    rig.process.set(PID, UInt64(9), _stat(), digest_of(UInt8(3)))
    rig.expected.seal("hostkeeper", "0.1.134", digest_of(UInt8(3)))
    var observer = rig.observer().with_run_of("hostkeeper", _one(JOB))

    var seen = observer.observe(_input("hostkeeper", List[String](), None), _deadline())
    assert_true(seen.state == ServiceState.live())
    assert_true(seen.version == VersionView.recorded("0.1.134", True))
    assert_true(seen.health == HealthView.not_probed())
    assert_false(Bool(seen.reason_token()))
    assert_equal(_joined(rig.manager.calls()), _joined(_two(JOB, JOB)))

    var other = observer.observe(_input("web", List[String](), None), _deadline())
    assert_true(other.state == ServiceState.unmonitored())
    assert_equal(_joined(rig.manager.calls()), _joined(_two(JOB, JOB)))


# Catches units given put in place of the units a manifest names, an empty list read as units, and a health URL of a given
# unit not probed: a manifest that names a unit is observed through it; given no units, a service with no run unit is
# unmonitored; given again, the last units stand; and the health URL of a manifest with no run unit is probed once per given
# unit that is active.
def test_a_manifest_that_names_units_wins_and_the_last_units_given_stand() raises:
    var rig = _Rig()
    rig.manager.set(NAMED, ActiveState.INACTIVE, None)
    rig.manager.set(JOB, ActiveState.ACTIVE, Optional[UInt32](PID))
    rig.process.set(PID, UInt64(9), _stat(), digest_of(UInt8(3)))
    var observer = rig.observer().with_run_of("hostkeeper", _one(JOB))
    var named = observer.observe(_input("hostkeeper", _one(NAMED), None), _deadline())
    assert_true(named.state == ServiceState.stopped())
    assert_equal(_joined(rig.manager.calls()), _joined(_two(NAMED, NAMED)))

    var none = rig.observer().with_run_of("hostkeeper", List[String]())
    var seen = none.observe(_input("hostkeeper", List[String](), None), _deadline())
    assert_true(seen.state == ServiceState.unmonitored())
    assert_equal(_joined(rig.manager.calls()), _joined(_two(NAMED, NAMED)))

    var url = "http://127.0.0.1:9400/healthz"
    rig.health.answer(url, UInt16(503))
    var again = rig.observer().with_run_of("hostkeeper", _one(NAMED)).with_run_of("hostkeeper", _one(JOB))
    var last = again.observe(_input("hostkeeper", List[String](), Optional[String](url)), _deadline())
    assert_true(last.state == ServiceState.live())
    assert_true(last.health == HealthView.unhealthy(UnhealthyReason.STATUS_NON_2XX))
    assert_equal(len(rig.health.requests()), 1)


# Catches the units of one service given put in place of another's: two services each given their own units are observed
# each through its own, and the units given again for the first leave the second's alone.
def test_services_given_units_each_keep_their_own() raises:
    var rig = _Rig()
    rig.manager.set(JOB, ActiveState.INACTIVE, None)
    rig.manager.set(NAMED, ActiveState.INACTIVE, None)
    var observer = rig.observer().with_run_of("hostkeeper", _one(JOB)).with_run_of("web", _one(NAMED))
    var first = observer.observe(_input("hostkeeper", List[String](), None), _deadline())
    assert_true(first.state == ServiceState.stopped())
    var second = observer.observe(_input("web", List[String](), None), _deadline())
    assert_true(second.state == ServiceState.stopped())
    assert_equal(_joined(rig.manager.calls()), _joined(_two(JOB, JOB)) + _joined(_two(NAMED, NAMED)))
    var again = observer.with_run_of("hostkeeper", _one(NAMED))
    _ = again.observe(_input("hostkeeper", List[String](), None), _deadline())
    _ = again.observe(_input("web", List[String](), None), _deadline())
    assert_equal(
        _joined(rig.manager.calls()),
        _joined(_two(JOB, JOB)) + _joined(_two(NAMED, NAMED)) + _joined(_two(NAMED, NAMED)) + _joined(_two(NAMED, NAMED)),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
